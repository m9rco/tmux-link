//! iOS transport. A private socket pair links UIKit input and terminal output to SSH.
mod handoff;
mod upload;
use anyhow::{Context, Result, bail, ensure};
use russh::{
    ChannelMsg, client,
    keys::{
        HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKeyOrCertificate,
        ssh_key::private::Ed25519Keypair,
    },
};
use std::{
    ffi::{CStr, CString, c_char},
    io::IoSlice,
    os::fd::{FromRawFd, IntoRawFd},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
    time::timeout,
};

struct PinnedHost(String);
impl client::Handler for PinnedHost {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        offered: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let PublicKeyOrCertificate::PublicKey { key, .. } = offered else {
            return Ok(false);
        };
        Ok(key.fingerprint(HashAlg::Sha256).to_string() == self.0)
    }
}

type DeviceIdentity<'a> = Option<(&'a [u8], &'a [u8])>;

#[derive(Clone)]
struct Peer<'a> {
    host: &'a str,
    port: u16,
    user: &'a str,
    pin: &'a str,
    key: PrivateKey,
    identity: DeviceIdentity<'a>,
}

enum WsStream {
    Rust(tokio::io::DuplexStream),
    Native(UnixStream),
}

impl tokio::io::AsyncRead for WsStream {
    fn poll_read(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Rust(s) => std::pin::Pin::new(s).poll_read(cx, buf),
            Self::Native(s) => std::pin::Pin::new(s).poll_read(cx, buf),
        }
    }
}

impl tokio::io::AsyncWrite for WsStream {
    fn poll_write(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        match self.get_mut() {
            Self::Rust(s) => std::pin::Pin::new(s).poll_write(cx, buf),
            Self::Native(s) => std::pin::Pin::new(s).poll_write(cx, buf),
        }
    }

    fn poll_flush(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Rust(s) => std::pin::Pin::new(s).poll_flush(cx),
            Self::Native(s) => std::pin::Pin::new(s).poll_flush(cx),
        }
    }

    fn poll_shutdown(
        self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        match self.get_mut() {
            Self::Rust(s) => std::pin::Pin::new(s).poll_shutdown(cx),
            Self::Native(s) => std::pin::Pin::new(s).poll_shutdown(cx),
        }
    }
}

pub type WsConnectFn = unsafe extern "C" fn(
    url: *const c_char,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
    cancel_fd: i32,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i32;

static WS_CONNECTOR: std::sync::RwLock<Option<WsConnectFn>> = std::sync::RwLock::new(None);

/// Register an optional platform-native WebSocket connector (e.g. Apple URLSessionWebSocketTask
/// on iOS) that returns an owned AF_UNIX stream descriptor bridged to the WebSocket.
/// Passing NULL restores the built-in rustls/tokio-tungstenite transport.
#[unsafe(no_mangle)]
pub extern "C" fn tl_set_ws_connector(connector: Option<WsConnectFn>) {
    if let Ok(mut slot) = WS_CONNECTOR.write() {
        *slot = connector;
    }
}

async fn connect_ws(url: &str, identity: DeviceIdentity<'_>) -> Result<WsStream> {
    let native = WS_CONNECTOR.read().ok().and_then(|slot| *slot);
    if let Some(connect_fn) = native
        && url.starts_with("wss://")
    {
        let c_url = CString::new(url).context("invalid WebSocket URL")?;
        let cert_owned = identity.map(|(c, _)| c.to_vec()).unwrap_or_default();
        let key_owned = identity.map(|(_, k)| k.to_vec()).unwrap_or_default();
        let (cancel_tx, cancel_rx) =
            std::os::unix::net::UnixStream::pair().context("create WebSocket cancellation pipe")?;
        let cancel_fd = cancel_rx.into_raw_fd();
        let (tx, rx) = tokio::sync::oneshot::channel::<Result<std::os::unix::net::UnixStream>>();
        tokio::task::spawn_blocking(move || {
            let mut err_buf = [0u8; 512];
            let (cert_ptr, cert_len) = if cert_owned.is_empty() {
                (std::ptr::null(), 0)
            } else {
                (cert_owned.as_ptr(), cert_owned.len())
            };
            let (key_ptr, key_len) = if key_owned.is_empty() {
                (std::ptr::null(), 0)
            } else {
                (key_owned.as_ptr(), key_owned.len())
            };
            let fd = unsafe {
                connect_fn(
                    c_url.as_ptr(),
                    cert_ptr,
                    cert_len,
                    key_ptr,
                    key_len,
                    cancel_fd,
                    err_buf.as_mut_ptr().cast::<c_char>(),
                    err_buf.len(),
                )
            };
            let outcome = if fd >= 0 {
                // Immediately wrap in an owned UnixStream so cancellation drops and closes the fd cleanly.
                let std_stream = unsafe { std::os::unix::net::UnixStream::from_raw_fd(fd) };
                std_stream
                    .set_nonblocking(true)
                    .map(|()| std_stream)
                    .map_err(anyhow::Error::from)
            } else {
                let end = err_buf
                    .iter()
                    .position(|&b| b == 0)
                    .unwrap_or(err_buf.len());
                let msg = String::from_utf8_lossy(&err_buf[..end]).trim().to_owned();
                Err(anyhow::anyhow!(if msg.is_empty() {
                    "native WebSocket connection failed".to_owned()
                } else {
                    msg
                }))
            };
            let _ = tx.send(outcome);
        });
        // Dropping this future closes cancel_tx immediately, aborting the native
        // TLS/WebSocket handshake before it finishes HTTP 101 on the relay.
        let std_stream = rx.await.context("native WebSocket connector cancelled")??;
        drop(cancel_tx);
        return Ok(WsStream::Native(UnixStream::from_std(std_stream)?));
    }
    let stream = match identity {
        Some((cert, key)) => tmux_link::websocket::connect_mtls(url, cert, key).await?,
        None => tmux_link::websocket::connect(url).await?,
    };
    Ok(WsStream::Rust(stream))
}

async fn authenticated(
    peer: Peer<'_>,
    mut output: Option<&mut Output>,
) -> Result<client::Handle<PinnedHost>> {
    let Peer {
        host,
        port,
        user,
        pin,
        key,
        identity,
    } = peer;
    if let Some(output) = output.as_deref_mut() {
        output.stage("connecting").await?;
    }
    let config = tmux_link::ssh_client_config();
    timeout(Duration::from_secs(20), async {
        let mut session = if port == 443 || host.starts_with("ws://") || host.starts_with("wss://")
        {
            let url = if host.starts_with("ws://") || host.starts_with("wss://") {
                host.to_owned()
            } else {
                format!("wss://{host}/tmux-link")
            };
            let stream = connect_ws(&url, identity).await?;
            if let Some(output) = output.as_deref_mut() {
                output.stage("ssh").await?;
            }
            client::connect_stream(Arc::new(config), stream, PinnedHost(pin.into())).await?
        } else {
            ensure!(identity.is_none(), "device certificate requires WSS");
            if let Some(output) = output.as_deref_mut() {
                output.stage("ssh").await?;
            }
            client::connect(Arc::new(config), (host, port), PinnedHost(pin.into())).await?
        };
        if let Some(output) = output.as_deref_mut() {
            output.stage("auth").await?;
        }
        ensure!(
            session
                .authenticate_publickey(user, PrivateKeyWithHashAlg::new(Arc::new(key), None))
                .await?
                .success(),
            "phone key rejected"
        );
        Ok(session)
    })
    .await?
}

struct Output {
    writer: tokio::net::unix::OwnedWriteHalf,
    framed: bool,
}

impl Output {
    async fn frame(&mut self, kind: u8, bytes: &[u8]) -> Result<()> {
        let len: u32 = bytes.len().try_into()?;
        let mut header = [0u8; 5];
        header[0] = kind;
        header[1..].copy_from_slice(&len.to_be_bytes());
        // Coalesce the 5-byte frame header and payload into a single socket write
        // so Swift never wakes up multiple times for one terminal chunk.
        if bytes.len() <= 4096 {
            let mut packet = [0u8; 5 + 4096];
            packet[..5].copy_from_slice(&header);
            packet[5..5 + bytes.len()].copy_from_slice(bytes);
            self.writer.write_all(&packet[..5 + bytes.len()]).await?;
            return Ok(());
        }
        let mut h_off = 0;
        let mut b_off = 0;
        while h_off < header.len() || b_off < bytes.len() {
            let written = if h_off < header.len() {
                self.writer
                    .write_vectored(&[
                        IoSlice::new(&header[h_off..]),
                        IoSlice::new(&bytes[b_off..]),
                    ])
                    .await?
            } else {
                self.writer.write(&bytes[b_off..]).await?
            };
            if written == 0 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WriteZero,
                    "failed to write terminal frame",
                )
                .into());
            }
            let h_take = written.min(header.len() - h_off);
            h_off += h_take;
            b_off += written - h_take;
        }
        Ok(())
    }

    async fn data(&mut self, bytes: &[u8]) -> Result<()> {
        if self.framed {
            for chunk in bytes.chunks(65536) {
                self.frame(0, chunk).await?;
            }
        } else {
            self.writer.write_all(bytes).await?;
        }
        Ok(())
    }

    async fn stage(&mut self, name: &str) -> Result<()> {
        if self.framed {
            self.frame(1, name.as_bytes()).await?;
        }
        Ok(())
    }
}

async fn heartbeat(
    session: &client::Handle<PinnedHost>,
    samples: tokio::sync::mpsc::Sender<u32>,
    mut probe_rx: tokio::sync::mpsc::Receiver<()>,
) -> Result<()> {
    loop {
        let start = tokio::time::Instant::now();
        let ping = session.send_ping();
        tokio::pin!(ping);
        match timeout(Duration::from_secs(6), &mut ping).await {
            Ok(result) => result?,
            Err(_) => {
                samples.send(u32::MAX).await?;
                // Bound total wait so a silently half-open socket after a Wi-Fi/5G
                // switch or iOS sleep disconnects promptly instead of hanging forever.
                timeout(Duration::from_secs(6), ping)
                    .await
                    .context("SSH heartbeat timed out")??;
            }
        }
        ensure!(!session.is_closed(), "SSH connection closed");
        let ms = start.elapsed().as_millis().min((u32::MAX - 1) as u128) as u32;
        samples.send(ms).await?;
        tokio::select! {
            _ = tokio::time::sleep(Duration::from_secs(5)) => {}
            Some(()) = probe_rx.recv() => {}
        }
    }
}

// Run one bounded, allowlisted tmux operation on a second channel of the
// authenticated SSH connection. Keep ordering with later keyboard input.
async fn page_pane(
    mut channel: russh::Channel<client::Msg>,
    id: u64,
    direction: &str,
) -> Result<()> {
    channel
        .exec(true, format!("tmux-link-page {id} {direction}"))
        .await?;
    channel.eof().await?;
    let mut status = None;
    while let Some(message) = channel.wait().await {
        match message {
            ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
            ChannelMsg::Failure | ChannelMsg::Close => break,
            _ => {}
        }
    }
    ensure!(status == Some(0), "tmux page request failed");
    Ok(())
}

async fn initial_pty_grid<R: tokio::io::AsyncRead + Unpin>(
    mut read: R,
    fitted: bool,
) -> Result<((u16, u16), impl tokio::io::AsyncRead + Unpin)> {
    let mut grid = (80, 24);
    let mut prefix = Vec::new();
    if fitted {
        // A hidden or suspended WebView may not report a size. read_to_end keeps
        // partial bytes on cancellation, so a late resize still reaches the pump.
        let mut first_frame = (&mut read).take(9);
        if let Ok(result) = timeout(
            Duration::from_millis(250),
            first_frame.read_to_end(&mut prefix),
        )
        .await
        {
            result?;
        }
        if let [1, 0, 0, 0, 4, a, b, c, d] = prefix[..] {
            let cols = u16::from_be_bytes([a, b]);
            let rows = u16::from_be_bytes([c, d]);
            if cols > 0 && rows > 0 {
                grid = (cols, rows);
                prefix.clear();
            }
        }
    }
    Ok((grid, std::io::Cursor::new(prefix).chain(read)))
}

// The tracked attach command writes one line before execing the tmux client.
fn attach_pid(line: &[u8]) -> Option<u32> {
    let raw = line.strip_suffix(b"\n")?;
    let pid = raw
        .strip_suffix(b"\r")
        .unwrap_or(raw)
        .strip_prefix(b"TLCLIENT ")?;
    if pid.is_empty() || pid.len() > 10 || !pid.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(pid)
        .ok()?
        .parse()
        .ok()
        .filter(|n| *n > 0)
}

// SSH accepts exec before the forced command has written its PID or tmux has
// taken ownership of the tty. Enabling input at that point can echo a user's
// first keystrokes into the PID preface. Wait for tmux output on tracked opens.
struct AttachStartup {
    acknowledgments: u8,
    preface: Option<Vec<u8>>,
    first_output: Option<Vec<u8>>,
}

impl AttachStartup {
    fn new(tracked: bool) -> Self {
        Self {
            acknowledgments: 0,
            preface: tracked.then(Vec::new),
            first_output: tracked.then(Vec::new),
        }
    }

    fn ready(&self) -> bool {
        self.acknowledgments == 2 && self.first_output.is_none()
    }

    async fn terminal_bytes(&mut self, output: &mut Output, data: &[u8]) -> Result<()> {
        if let Some(pending) = &mut self.first_output {
            // A server may send tmux's initial queries before both SSH replies.
            // Forward those queries after ready so xterm can answer immediately.
            ensure!(
                pending.len() + data.len() <= 256 * 1024,
                "too much terminal data before SSH acknowledgment"
            );
            pending.extend_from_slice(data);
            Ok(())
        } else {
            output.data(data).await
        }
    }

    async fn data(&mut self, output: &mut Output, mut data: &[u8]) -> Result<()> {
        if let Some(line) = &mut self.preface {
            let length = data.len().min(32 - line.len());
            let end = data[..length].iter().position(|b| *b == b'\n');
            let consumed = end.map_or(length, |pos| pos + 1);
            line.extend_from_slice(&data[..consumed]);
            data = &data[consumed..];
            if end.is_none() && line.len() < 32 {
                return Ok(());
            }
            if let Some(pid) = attach_pid(line) {
                output.frame(4, &pid.to_be_bytes()).await?;
            } else {
                let bytes = std::mem::take(line);
                self.terminal_bytes(output, &bytes).await?;
            }
            self.preface = None;
        }
        self.terminal_bytes(output, data).await
    }

    async fn forward(&mut self, output: &mut Output, message: ChannelMsg) -> Result<bool> {
        let was_ready = self.ready();
        match message {
            ChannelMsg::Data { data } => self.data(output, &data).await?,
            ChannelMsg::ExtendedData { data, .. } => output.data(&data).await?,
            ChannelMsg::Close | ChannelMsg::Eof => return Ok(false),
            ChannelMsg::Success => self.acknowledgments = (self.acknowledgments + 1).min(2),
            ChannelMsg::Failure => bail!("remote PTY or shell request failed"),
            _ => {}
        }
        if !was_ready
            && self.acknowledgments == 2
            && self
                .first_output
                .as_ref()
                .is_none_or(|data| !data.is_empty())
        {
            output.stage("ready").await?;
            if let Some(data) = self.first_output.take() {
                output.data(&data).await?;
            }
        }
        Ok(true)
    }
}

async fn run(
    (session, channel): handoff::SessionChannel,
    read: tokio::net::unix::OwnedReadHalf,
    mut output: Output,
    target: Option<u64>,
    peer: Peer<'_>,
    fit_initial_grid: bool,
    tracked: bool,
) -> Result<()> {
    output.stage("attaching").await?;
    let (mut applied_grid, read) = initial_pty_grid(read, fit_initial_grid).await?;
    let mut read = BufReader::with_capacity(8192, read);
    let channel = timeout(Duration::from_secs(20), async {
        channel
            .request_pty(
                true,
                "xterm-256color",
                applied_grid.0.into(),
                applied_grid.1.into(),
                0,
                0,
                &[],
            )
            .await?;
        if let Some(id) = target {
            let attach = if tracked {
                "tmux-link-attach-context"
            } else {
                "tmux-link-attach"
            };
            channel.exec(true, format!("{attach} {id}")).await?;
        } else {
            channel.request_shell(true).await?;
        }
        Ok::<_, anyhow::Error>(channel)
    })
    .await??;
    let (mut ssh_rx, ssh_tx) = channel.split();
    // Independent pumps keep Ctrl-C responsive while the phone renders a burst of output.
    let (page_errors, mut page_error_rx) = tokio::sync::mpsc::channel(1);
    let (probe_tx, probe_rx) = tokio::sync::mpsc::channel::<()>(1);
    let upload = async {
        let mut kind = [0; 1];
        let mut bytes = Vec::new();
        let mut paging_connection: Option<client::Handle<PinnedHost>> = None;
        while read.read(&mut kind).await? != 0 {
            let count = read.read_u32().await? as usize;
            ensure!(count <= 65536, "input frame too large");
            match kind[0] {
                0 => {
                    bytes.resize(count, 0);
                    read.read_exact(&mut bytes).await?;
                    ssh_tx.data(&bytes[..]).await?;
                }
                1 if count == 4 => {
                    let cols = read.read_u16().await?;
                    let rows = read.read_u16().await?;
                    if !fit_initial_grid || applied_grid != (cols, rows) {
                        ssh_tx.window_change(cols.into(), rows.into(), 0, 0).await?;
                        applied_grid = (cols, rows);
                    }
                }
                2 if count == 1 => {
                    let id = target.context("paging requires a named session")?;
                    let direction = match read.read_u8().await? {
                        0 => "down",
                        1 => "up",
                        _ => bail!("invalid page direction"),
                    };
                    // MaxSessions=1 permits the PTY but disallows a second
                    // channel. Reuse a separately authenticated connection there.
                    let result = timeout(Duration::from_secs(5), async {
                        let control = paging_connection.as_ref().unwrap_or(&session);
                        let channel = match control.channel_open_session().await {
                            Ok(channel) => channel,
                            // OpenSSH may still count the previous page channel against
                            // MaxSessions even after sending its close. No command has
                            // been submitted on the denied channel, so a fresh one is safe.
                            Err(russh::Error::ChannelOpenFailure(_)) => {
                                let control = authenticated(peer.clone(), None).await?;
                                let channel = control.channel_open_session().await?;
                                paging_connection = Some(control);
                                channel
                            }
                            Err(error) => return Err(error.into()),
                        };
                        page_pane(channel, id, direction).await
                    })
                    .await;
                    if !matches!(result, Ok(Ok(()))) {
                        paging_connection = None;
                        let _ = page_errors.try_send(());
                    }
                }
                3 if count == 0 => {
                    let _ = probe_tx.try_send(());
                }
                _ => bail!("invalid input frame"),
            }
        }
        Ok::<(), anyhow::Error>(())
    };
    let framed = output.framed;
    let (samples, mut sample_rx) = tokio::sync::mpsc::channel::<u32>(1);
    let download = async {
        let mut startup = AttachStartup::new(tracked);
        let deadline = tokio::time::sleep(Duration::from_secs(20));
        tokio::pin!(deadline);
        loop {
            let message = tokio::select! {
                message = ssh_rx.wait() => match message {
                    Some(message) => message,
                    None => break,
                },
                Some(()) = page_error_rx.recv(), if framed => {
                    output.frame(3, &[]).await?;
                    continue;
                }
                Some(ms) = sample_rx.recv(), if framed && startup.ready() => {
                    output.frame(2, &ms.to_be_bytes()).await?;
                    continue;
                }
                _ = &mut deadline, if framed && !startup.ready() => {
                    if startup.acknowledgments < 2 {
                        bail!("remote PTY or command acknowledgment timed out");
                    }
                    bail!("remote tmux did not start");
                }
            };
            if !startup.forward(&mut output, message).await? {
                break;
            }
        }
        Ok::<(), anyhow::Error>(())
    };
    let result = tokio::select! {
        result = upload => result,
        result = download => result,
        result = heartbeat(&session, samples, probe_rx), if framed => result,
    };
    // Close even when input validation failed, with a bounded shutdown wait.
    let disconnected = timeout(
        Duration::from_secs(5),
        session.disconnect(russh::Disconnect::ByApplication, "", "en"),
    )
    .await;
    result?;
    disconnected??;
    Ok(())
}

/// Blocks on a worker thread. Takes ownership of fd. Returns NULL or owned error text.
/// # Safety
/// Supply a connected Unix stream fd, valid NUL-terminated UTF-8 strings and a 32-byte seed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tl_connect(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
) -> *mut c_char {
    unsafe { tl_open(fd, host, port, user, pin, seed, -1) }
}

/// # Safety
/// Same ownership and pointer requirements as tl_connect. -1 opens the legacy picker,
/// -2 lists sessions, and a nonnegative number attaches to that exact tmux session ID.
/// Values <= -3 read a snapshot for ID (-3 - target), in 0..=i64::MAX-2.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tl_open(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    target: i64,
) -> *mut c_char {
    unsafe { open_inner(fd, host, port, user, pin, seed, target.into(), None, false) }
}

/// # Safety
/// Same fd, strings and seed requirements as tl_open. Supply readable buffers
/// of the specified lengths for the DER leaf and DER PKCS#8 key, or two NULL/0 pairs.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_open_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    target: i64,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let credentials = Some((cert_der, cert_len, key_pkcs8, key_len));
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            target.into(),
            credentials,
            false,
        )
    }
}

/// # Safety
/// Same requirements as tl_open_secure. A terminal caller replies to "attaching"
/// with its measured grid in the usual resize frame before sending any other input.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_open_secure_fitted(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    target: i64,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let credentials = Some((cert_der, cert_len, key_pkcs8, key_len));
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            target.into(),
            credentials,
            true,
        )
    }
}

/// Attach and receive the exact tmux client PID, or query that client's active pane.
/// A zero client PID is reserved for the initial fitted PTY attach.
/// # Safety
/// Same requirements as tl_open_secure.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_agent_context_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    id: i64,
    client_pid: u32,
    cert: *const u8,
    cert_len: usize,
    pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let target = if client_pid == 0 {
        Target::TrackedTerminal(id)
    } else {
        Target::AgentContext(id, client_pid)
    };
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            target,
            Some((cert, cert_len, pkcs8, key_len)),
            client_pid == 0,
        )
    }
}

/// Reads the host-native, read-only v2 snapshot for a nonnegative tmux session ID.
/// # Safety
/// Same fd, pointer and identity requirements as tl_open_secure.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_snapshot_v2_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    session_id: i64,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let credentials = Some((cert_der, cert_len, key_pkcs8, key_len));
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            Target::SnapshotV2(session_id),
            credentials,
            false,
        )
    }
}

/// Run one scoped managed-session operation over the same pinned SSH channel as snapshots.
/// # Safety
/// Same requirements as tl_open_secure; action must be a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_managed_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    session_id: i64,
    action: *const c_char,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let action = if action.is_null() {
        ""
    } else {
        unsafe { CStr::from_ptr(action) }.to_str().unwrap_or("")
    };
    let credentials = Some((cert_der, cert_len, key_pkcs8, key_len));
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            Target::Managed(session_id, action),
            credentials,
            false,
        )
    }
}

/// Claim a question or return a model reply through the pinned SSH channel.
/// # Safety
/// Same ownership and identity requirements as tl_managed_secure. Supply a valid
/// instance C string. For finish, provide a ticket and a readable JSON buffer.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_advice_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    session_id: i64,
    instance: *const c_char,
    ticket: *const c_char,
    payload: *const u8,
    size: usize,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let instance = if instance.is_null() {
        ""
    } else {
        unsafe { CStr::from_ptr(instance) }.to_str().unwrap_or("")
    };
    let ticket =
        (!ticket.is_null()).then(|| unsafe { CStr::from_ptr(ticket) }.to_str().unwrap_or(""));
    let data = match (payload.is_null(), size) {
        (true, 0) => Some(&[][..]),
        (false, 1..=tmux_link::MAX_ADVICE_RESPONSE) => {
            Some(unsafe { std::slice::from_raw_parts(payload, size) })
        }
        _ => None,
    };
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            Target::Advice(session_id, instance, ticket, data),
            Some((cert_der, cert_len, key_pkcs8, key_len)),
            false,
        )
    }
}

/// Create a new detached tmux session over the pinned SSH channel.
/// # Safety
/// Same ownership and identity requirements as tl_open_secure. Supply either (NULL, 0)
/// or a readable UTF-8 JSON buffer of at most MAX_NEW_SESSION_REQUEST bytes.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn tl_new_session_secure(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    payload: *const u8,
    size: usize,
    cert_der: *const u8,
    cert_len: usize,
    key_pkcs8: *const u8,
    key_len: usize,
) -> *mut c_char {
    let data = match (payload.is_null(), size) {
        (true, 0) => Some(&[][..]),
        (false, 0..=tmux_link::MAX_NEW_SESSION_REQUEST) => {
            Some(unsafe { std::slice::from_raw_parts(payload, size) })
        }
        _ => None,
    };
    unsafe {
        open_inner(
            fd,
            host,
            port,
            user,
            pin,
            seed,
            Target::NewSession(data),
            Some((cert_der, cert_len, key_pkcs8, key_len)),
            false,
        )
    }
}

#[derive(Clone, Copy)]
enum Target<'a> {
    Terminal(Option<u64>),
    TrackedTerminal(i64),
    AgentContext(i64, u32),
    List,
    NewSession(Option<&'a [u8]>),
    Upload(upload::Request<'a>),
    SnapshotV1(i64),
    SnapshotV2(i64),
    Managed(i64, &'a str),
    Advice(i64, &'a str, Option<&'a str>, Option<&'a [u8]>),
}

impl From<i64> for Target<'_> {
    fn from(target: i64) -> Self {
        match target {
            -1 => Self::Terminal(None),
            -2 => Self::List,
            ..=-3 => Self::SnapshotV1(-3 - target),
            id => Self::Terminal(Some(id as u64)),
        }
    }
}

type CredentialBuffers = (*const u8, usize, *const u8, usize);

#[allow(clippy::too_many_arguments)]
unsafe fn open_inner(
    fd: i32,
    host: *const c_char,
    port: u16,
    user: *const c_char,
    pin: *const c_char,
    seed: *const u8,
    target: Target<'_>,
    credentials: Option<CredentialBuffers>,
    fit_initial_grid: bool,
) -> *mut c_char {
    let socket = unsafe { std::os::unix::net::UnixStream::from_raw_fd(fd) };
    let result = (|| -> Result<()> {
        ensure!(
            !matches!(target, Target::SnapshotV2(id) | Target::TrackedTerminal(id) | Target::AgentContext(id, _) if id < 0),
            "invalid snapshot ID"
        );
        if let Target::Managed(id, action) = target {
            ensure!(
                id >= 0 && tmux_link::managed_remote_action(action).is_some(),
                "invalid managed request"
            );
        }
        if let Target::NewSession(body) = target {
            let _ = body.context("invalid new session request")?;
        }
        if let Target::Advice(id, instance, ticket, body) = target {
            ensure!(
                id >= 0 && tmux_link::valid_managed_instance(instance),
                "invalid managed request"
            );
            let data = body.context("invalid advice payload")?;
            ensure!(
                match ticket {
                    None => data.is_empty(),
                    Some(t) => tmux_link::valid_advice_ticket(t) && !data.is_empty(),
                },
                "invalid advice request"
            );
        }
        let identity = match credentials {
            None => None,
            Some((cert, 0, key, 0)) if cert.is_null() && key.is_null() => None,
            Some((cert, cert_len, key, key_len)) => {
                ensure!(
                    !cert.is_null()
                        && !key.is_null()
                        && (1..=65536).contains(&cert_len)
                        && (1..=65536).contains(&key_len),
                    "invalid device identity"
                );
                Some(unsafe {
                    (
                        std::slice::from_raw_parts(cert, cert_len),
                        std::slice::from_raw_parts(key, key_len),
                    )
                })
            }
        };
        ensure!(
            !host.is_null() && !user.is_null() && !pin.is_null() && !seed.is_null(),
            "invalid peer"
        );
        let host = unsafe { CStr::from_ptr(host) }.to_str()?;
        let user = unsafe { CStr::from_ptr(user) }.to_str()?;
        let pin = unsafe { CStr::from_ptr(pin) }.to_str()?;
        let key = Ed25519Keypair::from_seed(unsafe { &*seed.cast::<[u8; 32]>() });
        socket.set_nonblocking(true)?;
        handoff::RUNTIME
            .as_ref()
            .context("starting SSH runtime")?
            .block_on(async {
                let (read, writer) = UnixStream::from_std(socket)?.into_split();
                let mut output = Output {
                    writer,
                    framed: credentials.is_some()
                        && matches!(target, Target::Terminal(_) | Target::TrackedTerminal(_)),
                };
                let peer = Peer {
                    host,
                    port,
                    user,
                    pin,
                    key: PrivateKey::from(key),
                    identity,
                };
                // Uploads listen for cancellation even during SSH authentication.
                if let Target::Upload(request) = target {
                    return upload::run(request, &peer, read, output).await;
                }
                let key = (!matches!(target, Target::Terminal(None)))
                    .then(|| handoff::PeerKey::from(&peer));
                if matches!(target, Target::Terminal(_) | Target::TrackedTerminal(_)) {
                    let connection =
                        handoff::open_channel(&peer, key.as_ref(), &mut output).await?;
                    return match target {
                        Target::Terminal(id) => {
                            run(connection, read, output, id, peer, fit_initial_grid, false).await
                        }
                        Target::TrackedTerminal(id) => {
                            run(
                                connection,
                                read,
                                output,
                                Some(id as u64),
                                peer,
                                fit_initial_grid,
                                true,
                            )
                            .await
                        }
                        _ => unreachable!(),
                    };
                }
                // One-shot RPCs never read input from the peer socket, so EOF on
                // that socket lets the caller cancel an in-flight SSH call immediately.
                let mut cancel_socket = read;
                let mut cancel_byte = [0u8; 1];
                let cancelled = cancel_socket.read(&mut cancel_byte);
                tokio::pin!(cancelled);
                let connection = tokio::select! {
                    biased;
                    _ = &mut cancelled => bail!("request cancelled"),
                    result = handoff::open_channel(&peer, key.as_ref(), &mut output) => result?,
                };
                let (command, limit) = match target {
                    Target::Terminal(_) | Target::TrackedTerminal(_) | Target::Upload(_) => {
                        unreachable!("handled before one-shot RPC path")
                    }
                    Target::AgentContext(id, pid) => {
                        (format!("tmux-link-agent-context {id} {pid}"), 4096)
                    }
                    Target::Advice(id, instance, ticket, _) => {
                        let command = match ticket {
                            None => format!("tmux-link-advisor-v2 claim {id} {instance}"),
                            Some(t) => format!("tmux-link-advisor-v2 finish {id} {instance} {t}"),
                        };
                        (command, 1024 * 1024)
                    }
                    Target::List => (String::from("tmux-link-list"), 1024 * 1024),
                    Target::NewSession(_) => (String::from("tmux-link-new-session-v1"), 64 * 1024),
                    Target::Managed(id, action) => {
                        (format!("tmux-link-managed-v1 {action} {id}"), 1024 * 1024)
                    }
                    Target::SnapshotV1(id) => (format!("tmux-link-snapshot {id}"), 128 * 1024),
                    // Two 32 KiB excerpts, plus room for JSON string escaping and metadata.
                    Target::SnapshotV2(id) => (format!("tmux-link-snapshot-v2 {id}"), 512 * 1024),
                };
                let capture = !matches!(target, Target::List);
                let managed = matches!(target, Target::Managed(..) | Target::Advice(..));
                let creating = matches!(target, Target::NewSession(_));
                let (session, mut channel) = connection;
                let rpc = timeout(Duration::from_secs(15), async {
                    channel.exec(true, command).await?;
                    if let Target::Advice(_, _, Some(_), Some(data))
                    | Target::NewSession(Some(data)) = target
                        && !data.is_empty()
                    {
                        channel.data(data).await?;
                    }
                    if capture {
                        channel.eof().await?;
                    }
                    let mut size = 0;
                    let mut status = None;
                    let mut error = Vec::new();
                    while let Some(message) = channel.wait().await {
                        match message {
                            ChannelMsg::Data { data } => {
                                size += data.len();
                                ensure!(size <= limit, "remote response too large");
                                output.data(&data).await?;
                            }
                            ChannelMsg::ExtendedData { data, .. } if capture => {
                                error.extend_from_slice(&data[..data.len().min(256 - error.len())]);
                            }
                            ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
                            ChannelMsg::Failure if creating => bail!("new session unsupported"),
                            ChannelMsg::Failure if managed => bail!("managed unsupported"),
                            ChannelMsg::Failure if capture => {
                                bail!("snapshot unsupported")
                            }
                            ChannelMsg::Failure => bail!("session list was refused"),
                            _ => {}
                        }
                    }
                    if capture && status != Some(0) {
                        let diagnostic = String::from_utf8_lossy(&error);
                        if creating {
                            if diagnostic.contains("unsupported request") {
                                bail!("new session unsupported");
                            }
                            if diagnostic.contains("duplicate session") {
                                bail!("duplicate session");
                            }
                            if diagnostic.contains("directory not found") {
                                bail!("directory not found");
                            }
                            if diagnostic.contains("invalid session name") {
                                bail!("invalid session name");
                            }
                            if diagnostic.contains("invalid directory") {
                                bail!("invalid directory");
                            }
                            bail!("new session unavailable");
                        }
                        if matches!(target, Target::AgentContext(..)) {
                            bail!("agent context unavailable");
                        }
                        if managed {
                            if diagnostic.contains("unsupported request") {
                                bail!("managed unsupported");
                            }
                            if diagnostic.contains("managed session changed") {
                                bail!("managed session changed");
                            }
                            bail!("managed unavailable");
                        }
                        if diagnostic.contains("unsupported request") {
                            bail!("snapshot unsupported");
                        }
                        if diagnostic.contains("snapshot pane in mode") {
                            bail!("snapshot pane in mode");
                        }
                        if diagnostic.contains("snapshot exceeds capture limit") {
                            bail!("snapshot exceeds capture limit");
                        }
                        bail!("snapshot unavailable");
                    }
                    ensure!(
                        status == Some(0),
                        "session list unavailable; check the host agent"
                    );
                    Ok(())
                });
                let outcome = tokio::select! {
                    biased;
                    _ = &mut cancelled => Err(anyhow::anyhow!("request cancelled")),
                    result = rpc => result.map_err(anyhow::Error::from).and_then(|r| r),
                };
                match outcome {
                    Ok(()) => {
                        if let Some(key) = key {
                            handoff::offer(key, session);
                        }
                        Ok(())
                    }
                    Err(error) => {
                        tokio::spawn(async move {
                            let _ = timeout(
                                Duration::from_secs(1),
                                session.disconnect(russh::Disconnect::ByApplication, "", "en"),
                            )
                            .await;
                        });
                        Err(error)
                    }
                }
            })
    })();
    result.err().map_or(std::ptr::null_mut(), |err| {
        CString::new(err.to_string().replace('\0', " "))
            .unwrap()
            .into_raw()
    })
}
/// # Safety
/// Supply readable NUL-terminated URL, ID and JSON strings and DER buffers of the
/// specified lengths for the duration of the call. The returned error is owned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tl_approve_pairing(
    url: *const c_char,
    id: *const c_char,
    request_json: *const c_char,
    cert: *const u8,
    cert_len: usize,
    key: *const u8,
    key_len: usize,
) -> *mut c_char {
    let result = (|| -> Result<()> {
        ensure!(
            !url.is_null()
                && !id.is_null()
                && !request_json.is_null()
                && !cert.is_null()
                && !key.is_null()
                && (1..=65536).contains(&cert_len)
                && (1..=65536).contains(&key_len),
            "invalid pairing arguments"
        );
        let url = unsafe { CStr::from_ptr(url) }.to_str()?;
        let id = unsafe { CStr::from_ptr(id) }.to_str()?;
        ensure!(
            id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid pairing ID"
        );
        let json = unsafe { CStr::from_ptr(request_json) }.to_str()?;
        ensure!(
            json.len() <= tmux_link::pairing::MAX_CONTROL,
            "pairing request too large"
        );
        let message: tmux_link::pairing::Request = serde_json::from_str(json)?;
        ensure!(
            matches!(message, tmux_link::pairing::Request::Approve { .. }),
            "expected pairing approval"
        );
        let cert = unsafe { std::slice::from_raw_parts(cert, cert_len) };
        let key = unsafe { std::slice::from_raw_parts(key, key_len) };
        handoff::RUNTIME
            .as_ref()
            .context("starting SSH runtime")?
            .block_on(async {
                async fn call(
                    url: &str,
                    cert: &[u8],
                    key: &[u8],
                    message: &tmux_link::pairing::Request,
                ) -> Result<tmux_link::pairing::Reply> {
                    timeout(Duration::from_secs(15), async {
                        let mut stream = connect_ws(url, Some((cert, key))).await?;
                        tmux_link::pairing::write(&mut stream, message).await?;
                        tmux_link::pairing::checked(tmux_link::pairing::read(&mut stream).await?)
                    })
                    .await?
                }
                let reply = call(url, cert, key, &message).await?;
                ensure!(
                    reply.id == id && reply.approved,
                    "unexpected pairing response"
                );
                for _ in 0..15 {
                    let reply = call(
                        url,
                        cert,
                        key,
                        &tmux_link::pairing::Request::Ready { id: id.to_owned() },
                    )
                    .await?;
                    if reply.ready {
                        return Ok(());
                    }
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
                anyhow::bail!("配对已确认，等待机器建立连接；保持机器上的配对命令运行后重试")
            })
    })();
    result.err().map_or(std::ptr::null_mut(), |err| {
        CString::new(err.to_string().replace('\0', " "))
            .unwrap()
            .into_raw()
    })
}

/// # Safety
/// Pass a non-null pointer returned by tl_connect or tl_approve_pairing exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tl_free_error(p: *mut c_char) {
    drop(unsafe { CString::from_raw(p) });
}

#[cfg(test)]
mod grid_tests {
    use super::*;

    #[test]
    fn tracked_attach_only_accepts_its_initial_pid_line() {
        assert_eq!(attach_pid(b"TLCLIENT 123\r\n"), Some(123));
        assert_eq!(attach_pid(b"TLCLIENT 1\n"), Some(1));
        for invalid in [
            b"TLCLIENT 0\n".as_slice(),
            b"TLCLIENT -1\n",
            b"banner\n",
            b"TLCLIENT 1 2\n",
            b"TLCLIENT 123",
            b"TLCLIENT 4294967296\n",
        ] {
            assert_eq!(attach_pid(invalid), None);
        }
    }

    async fn startup_frames(
        tracked: bool,
        messages: Vec<ChannelMsg>,
        ready_after: usize,
    ) -> Vec<(u8, Vec<u8>)> {
        let (mut reader, writer) = UnixStream::pair().unwrap();
        let mut output = Output {
            writer: writer.into_split().1,
            framed: true,
        };
        let mut startup = AttachStartup::new(tracked);
        for (index, message) in messages.into_iter().enumerate() {
            startup.forward(&mut output, message).await.unwrap();
            assert_eq!(startup.ready(), index + 1 >= ready_after);
        }
        drop(output);
        let mut frames = Vec::new();
        while let Ok(kind) = reader.read_u8().await {
            let mut bytes = vec![0; reader.read_u32().await.unwrap() as usize];
            reader.read_exact(&mut bytes).await.unwrap();
            frames.push((kind, bytes));
        }
        frames
    }

    #[tokio::test]
    async fn tracked_ready_follows_ssh_acks_and_preserves_the_first_tmux_query() {
        let data = |s: &'static str| ChannelMsg::Data { data: s.into() };
        for acknowledgments_first in [true, false] {
            let mut messages = vec![data("TLCLI"), data("ENT 42\r\n")];
            let acks = [ChannelMsg::Success, ChannelMsg::Success];
            if acknowledgments_first {
                messages.splice(0..0, acks);
                messages.push(data("\x1b[c"));
            } else {
                messages.push(data("\x1b[c"));
                messages.extend(acks);
            }
            messages.push(data("prompt"));
            assert_eq!(
                startup_frames(true, messages, 5).await,
                [
                    (4, 42_u32.to_be_bytes().to_vec()),
                    (1, b"ready".to_vec()),
                    (0, b"\x1b[c".to_vec()),
                    (0, b"prompt".to_vec()),
                ]
            );
        }
    }

    #[tokio::test]
    async fn untracked_or_unrecognized_preface_keeps_the_terminal_usable() {
        for tracked in [false, true] {
            let messages = vec![
                ChannelMsg::Success,
                ChannelMsg::Success,
                ChannelMsg::Data {
                    data: "banner\n".into(),
                },
            ];
            assert_eq!(
                startup_frames(tracked, messages, if tracked { 3 } else { 2 }).await,
                [(1, b"ready".to_vec()), (0, b"banner\n".to_vec())]
            );
        }
    }

    #[tokio::test]
    async fn interrupted_first_frame_is_replayed_and_legacy_open_never_waits_for_input() {
        let (mut producer, input) = tokio::io::duplex(64);
        let (grid, input) = timeout(Duration::from_millis(20), initial_pty_grid(input, false))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(grid, (80, 24));
        let resize = [1, 0, 0, 0, 4, 0, 53, 0, 31];
        producer.write_all(&resize[..3]).await.unwrap();
        let (grid, mut input) = timeout(Duration::from_secs(2), initial_pty_grid(input, true))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(grid, (80, 24));
        producer.write_all(&resize[3..]).await.unwrap();
        let mut replay = [0; 9];
        input.read_exact(&mut replay).await.unwrap();
        assert_eq!(replay, resize);
    }

    #[tokio::test]
    async fn coalesced_and_vectored_output_frames_preserve_exact_wire_format() {
        let (mut reader, writer) = UnixStream::pair().unwrap();
        let mut output = Output {
            writer: writer.into_split().1,
            framed: true,
        };
        let small = b"hello terminal".to_vec();
        let large: Vec<u8> = (0..20_000).map(|i| (i % 251) as u8).collect();
        let small_copy = small.clone();
        let large_copy = large.clone();
        let producer = tokio::spawn(async move {
            output.frame(1, b"ready").await.unwrap();
            output.frame(0, &small_copy).await.unwrap();
            output.frame(0, &large_copy).await.unwrap();
        });
        for (expected_kind, expected_payload) in [
            (1u8, b"ready".as_slice()),
            (0u8, small.as_slice()),
            (0u8, large.as_slice()),
        ] {
            let mut header = [0u8; 5];
            reader.read_exact(&mut header).await.unwrap();
            assert_eq!(header[0], expected_kind);
            let len = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
            assert_eq!(len, expected_payload.len());
            let mut payload = vec![0u8; len];
            reader.read_exact(&mut payload).await.unwrap();
            assert_eq!(payload, expected_payload);
        }
        producer.await.unwrap();
    }

    #[test]
    fn cancelling_stalled_list_rpc_returns_promptly_without_waiting_for_network() {
        use std::{
            net::{Shutdown, TcpListener},
            os::fd::IntoRawFd,
            os::unix::net::UnixStream as StdUnixStream,
            time::Instant,
        };
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let _accept_guard = std::thread::spawn(move || {
            let (_stream, _) = listener.accept().unwrap();
            std::thread::sleep(Duration::from_secs(5));
        });
        let (client_sock, worker_sock) = StdUnixStream::pair().unwrap();
        let host = CString::new("127.0.0.1").unwrap();
        let user = CString::new("fixture").unwrap();
        let pin = CString::new("SHA256:unused").unwrap();
        let seed = [7u8; 32];
        let started = Instant::now();
        let cancel = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(80));
            let _ = client_sock.shutdown(Shutdown::Both);
        });
        let err_ptr = unsafe {
            tl_open_secure(
                worker_sock.into_raw_fd(),
                host.as_ptr(),
                port,
                user.as_ptr(),
                pin.as_ptr(),
                seed.as_ptr(),
                -2,
                std::ptr::null(),
                0,
                std::ptr::null(),
                0,
            )
        };
        cancel.join().unwrap();
        assert!(!err_ptr.is_null());
        let msg = unsafe { CStr::from_ptr(err_ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { tl_free_error(err_ptr) };
        assert_eq!(msg, "request cancelled");
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[tokio::test]
    async fn consumes_only_a_complete_valid_first_resize() {
        for first in [
            [1, 0, 0, 0, 4, 0, 53, 0, 31],
            [0, 0, 0, 0, 4, b'a', b'b', b'c', b'd'],
        ] {
            let (mut writer, input) = tokio::io::duplex(64);
            writer.write_all(&first).await.unwrap();
            writer.write_all(b"next").await.unwrap();
            writer.shutdown().await.unwrap();
            let (grid, mut input) = initial_pty_grid(input, true).await.unwrap();
            let mut rest = Vec::new();
            input.read_to_end(&mut rest).await.unwrap();
            if first[0] == 1 {
                assert_eq!(grid, (53, 31));
                assert_eq!(rest, b"next");
            } else {
                assert_eq!(grid, (80, 24));
                assert_eq!(rest, [&first[..], b"next"].concat());
            }
        }
    }

    #[tokio::test]
    async fn native_ws_connector_bridges_wss_streams_and_propagates_errors() {
        use std::os::fd::IntoRawFd;
        use std::os::unix::net::UnixStream as StdUnixStream;

        unsafe extern "C" fn mock_ok(
            url: *const c_char,
            cert_der: *const u8,
            cert_len: usize,
            key_pkcs8: *const u8,
            key_len: usize,
            cancel_fd: i32,
            _err_buf: *mut c_char,
            _err_buf_len: usize,
        ) -> i32 {
            if cancel_fd >= 0 {
                let _ = unsafe { StdUnixStream::from_raw_fd(cancel_fd) };
            }
            let url_str = unsafe { CStr::from_ptr(url) }.to_str().unwrap_or("");
            if !url_str.starts_with("wss://")
                || cert_der.is_null()
                || cert_len == 0
                || key_pkcs8.is_null()
                || key_len == 0
            {
                return -1;
            }
            let (mut server_end, client_end) = StdUnixStream::pair().unwrap();
            std::thread::spawn(move || {
                use std::io::{Read, Write};
                let mut buf = [0u8; 4];
                if server_end.read_exact(&mut buf).is_ok() {
                    let _ = server_end.write_all(&buf);
                }
            });
            client_end.into_raw_fd()
        }

        unsafe extern "C" fn mock_err(
            _url: *const c_char,
            _cert_der: *const u8,
            _cert_len: usize,
            _key_pkcs8: *const u8,
            _key_len: usize,
            cancel_fd: i32,
            err_buf: *mut c_char,
            err_buf_len: usize,
        ) -> i32 {
            if cancel_fd >= 0 {
                let _ = unsafe { StdUnixStream::from_raw_fd(cancel_fd) };
            }
            let msg = b"mock native ws failure\0";
            let n = msg.len().min(err_buf_len);
            unsafe {
                std::ptr::copy_nonoverlapping(msg.as_ptr(), err_buf.cast::<u8>(), n);
            }
            -1
        }

        tl_set_ws_connector(Some(mock_ok));
        let mut stream = connect_ws("wss://center.example/tmux-link", Some((b"cert", b"key")))
            .await
            .unwrap();
        stream.write_all(b"ping").await.unwrap();
        let mut echoed = [0u8; 4];
        stream.read_exact(&mut echoed).await.unwrap();
        assert_eq!(&echoed, b"ping");
        drop(stream);

        tl_set_ws_connector(Some(mock_err));
        let err = connect_ws("wss://center.example/tmux-link", None)
            .await
            .err()
            .unwrap();
        assert_eq!(err.to_string(), "mock native ws failure");

        tl_set_ws_connector(None);
    }
}
