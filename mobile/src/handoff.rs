use super::{Output, Peer, PinnedHost, authenticated};
use anyhow::{Context, Result};
use russh::{Channel, client, keys::HashAlg};
use sha2::{Digest, Sha256};
use std::{
    sync::{LazyLock, Mutex},
    time::Duration,
};
use tokio::{
    runtime::{Builder, Runtime},
    time::{Instant, sleep_until, timeout},
};

// Network tasks must keep running after the blocking list call returns to UIKit.
pub(super) static RUNTIME: LazyLock<std::io::Result<Runtime>> = LazyLock::new(|| {
    Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
});

#[derive(PartialEq, Eq)]
pub(super) struct PeerKey {
    endpoint: String,
    port: u16,
    user: String,
    host_pin: String,
    phone_key: russh::keys::ssh_key::Fingerprint,
    device: Option<([u8; 32], [u8; 32])>,
}

impl From<&Peer<'_>> for PeerKey {
    fn from(peer: &Peer<'_>) -> Self {
        Self {
            endpoint: peer.host.to_owned(),
            port: peer.port,
            user: peer.user.to_owned(),
            host_pin: peer.pin.to_owned(),
            phone_key: peer.key.fingerprint(HashAlg::Sha256),
            device: peer
                .identity
                .map(|(cert, key)| (Sha256::digest(cert).into(), Sha256::digest(key).into())),
        }
    }
}

struct ListedSession {
    peer: PeerKey,
    expires: Instant,
    session: client::Handle<PinnedHost>,
}

struct PoolState {
    entries: Vec<ListedSession>,
    reaper_running: bool,
}

// Keep at most one idle SSH transport so list -> attach handoff is instant
// without hoarding standby tunnels on hosts with a 4-worker pool.
static LISTED: Mutex<PoolState> = Mutex::new(PoolState {
    entries: Vec::new(),
    reaper_running: false,
});
const LIST_HANDOFF: Duration = Duration::from_secs(8);
const MAX_IDLE_SESSIONS: usize = 1;

fn disconnect_soon(sessions: Vec<client::Handle<PinnedHost>>) {
    for session in sessions {
        if !session.is_closed() {
            tokio::spawn(async move {
                let _ = timeout(
                    Duration::from_secs(1),
                    session.disconnect(russh::Disconnect::ByApplication, "", "en"),
                )
                .await;
            });
        }
    }
}

fn prune_locked(entries: &mut Vec<ListedSession>, now: Instant) -> Vec<client::Handle<PinnedHost>> {
    let mut dropped = Vec::new();
    let mut i = 0;
    while i < entries.len() {
        if entries[i].expires <= now || entries[i].session.is_closed() {
            let entry = entries.remove(i);
            if !entry.session.is_closed() {
                dropped.push(entry.session);
            }
        } else {
            i += 1;
        }
    }
    dropped
}

fn ensure_reaper() {
    tokio::spawn(async {
        loop {
            let (next_expiry, dropped) = {
                let mut pool = LISTED.lock().unwrap();
                let now = Instant::now();
                let dropped = prune_locked(&mut pool.entries, now);
                let next = pool.entries.iter().map(|e| e.expires).min();
                if next.is_none() {
                    pool.reaper_running = false;
                }
                (next, dropped)
            };
            disconnect_soon(dropped);
            let Some(deadline) = next_expiry else {
                break;
            };
            sleep_until(deadline).await;
        }
    });
}

pub(super) fn offer(peer: PeerKey, session: client::Handle<PinnedHost>) {
    if session.is_closed() {
        return;
    }
    let now = Instant::now();
    let expires = now + LIST_HANDOFF;
    let (dropped, start_reaper) = {
        let mut pool = LISTED.lock().unwrap();
        let mut dropped = prune_locked(&mut pool.entries, now);
        pool.entries.push(ListedSession {
            peer,
            expires,
            session,
        });
        while pool.entries.len() > MAX_IDLE_SESSIONS {
            let oldest = pool.entries.remove(0);
            if !oldest.session.is_closed() {
                dropped.push(oldest.session);
            }
        }
        let start = !pool.reaper_running;
        if start {
            pool.reaper_running = true;
        }
        (dropped, start)
    };
    disconnect_soon(dropped);
    if start_reaper {
        ensure_reaper();
    }
}

fn take(peer: &PeerKey) -> Option<client::Handle<PinnedHost>> {
    let now = Instant::now();
    let (found, dropped) = {
        let mut pool = LISTED.lock().unwrap();
        let dropped = prune_locked(&mut pool.entries, now);
        // Prefer the newest idle handle for this peer (LIFO).
        let found = pool
            .entries
            .iter()
            .rposition(|entry| &entry.peer == peer)
            .map(|idx| pool.entries.remove(idx).session);
        (found, dropped)
    };
    disconnect_soon(dropped);
    found
}

pub(super) type SessionChannel = (client::Handle<PinnedHost>, Channel<client::Msg>);

pub(super) async fn open_channel(
    peer: &Peer<'_>,
    key: Option<&PeerKey>,
    output: &mut Output,
) -> Result<SessionChannel> {
    if let Some(session) = key.and_then(take) {
        if let Ok(Ok(channel)) =
            timeout(Duration::from_secs(2), session.channel_open_session()).await
        {
            return Ok((session, channel));
        }
        // Release the underlying WebSocket/host tunnel immediately on reuse failure.
        disconnect_soon(vec![session]);
    }
    // Retry only the channel open. No PTY, attach command, or keystroke has
    // been sent, so a half-open standby cannot duplicate a remote operation.
    let session = authenticated(peer.clone(), Some(output)).await?;
    let channel = timeout(Duration::from_secs(20), session.channel_open_session())
        .await
        .context("SSH channel open timed out")??;
    Ok((session, channel))
}

#[cfg(test)]
mod tests {
    use super::*;
    use russh::keys::{PrivateKey, ssh_key::private::Ed25519Keypair};

    #[test]
    fn handoff_is_bound_to_route_user_and_both_authentications() {
        let peer = Peer {
            host: "wss://center.example/tmux-link/session/first",
            port: 443,
            user: "builder",
            pin: "pinned-host-key",
            key: PrivateKey::from(Ed25519Keypair::from_seed(&[1; 32])),
            identity: Some((b"cert-a", b"key-a")),
        };
        let listed = PeerKey::from(&peer);
        assert!(listed == PeerKey::from(&peer.clone()));
        for other in [
            Peer {
                host: "wss://center.example/tmux-link/session/second",
                ..peer.clone()
            },
            Peer {
                port: 8443,
                ..peer.clone()
            },
            Peer {
                user: "other",
                ..peer.clone()
            },
            Peer {
                pin: "rotated-host-key",
                ..peer.clone()
            },
            Peer {
                key: PrivateKey::from(Ed25519Keypair::from_seed(&[2; 32])),
                ..peer.clone()
            },
            Peer {
                identity: Some((b"cert-b", b"key-a")),
                ..peer.clone()
            },
            Peer {
                identity: Some((b"cert-a", b"key-b")),
                ..peer.clone()
            },
            Peer {
                identity: None,
                ..peer.clone()
            },
        ] {
            assert!(listed != PeerKey::from(&other));
        }
    }
}
