// SPDX-License-Identifier: Apache-2.0
//! An in-memory Tailcat for tests: servers get addresses, dialing checks the allowlist
//! the way WireGuard would, and streams are pipes.

use crate::net::{Keys, Listener, Net, Server, ServerConfig, Stream};
use std::collections::{HashMap, VecDeque};
use std::io;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};

#[derive(Default)]
struct Pipe {
    q: Mutex<(VecDeque<u8>, bool)>,
    cv: Condvar,
}

impl Pipe {
    fn close(&self) {
        self.q.lock().unwrap().1 = true;
        self.cv.notify_all();
    }
}

pub struct End {
    rx: Arc<Pipe>,
    tx: Arc<Pipe>,
}

impl Stream for End {
    fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        let mut g = self.rx.q.lock().unwrap();
        loop {
            if !g.0.is_empty() {
                let n = buf.len().min(g.0.len());
                for (i, b) in g.0.drain(..n).enumerate() {
                    buf[i] = b;
                }
                return Ok(n);
            }
            if g.1 {
                return Ok(0);
            }
            g = self.rx.cv.wait(g).unwrap();
        }
    }
    fn write_all(&self, data: &[u8]) -> io::Result<()> {
        let mut g = self.tx.q.lock().unwrap();
        if g.1 {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        g.0.extend(data);
        self.tx.cv.notify_all();
        Ok(())
    }
    fn close(&self) {
        self.rx.close();
        self.tx.close();
    }
}

fn pair() -> (Arc<End>, Arc<End>) {
    let (a, b) = (Arc::new(Pipe::default()), Arc::new(Pipe::default()));
    (Arc::new(End { rx: a.clone(), tx: b.clone() }), Arc::new(End { rx: b, tx: a }))
}

#[derive(Default)]
struct Queue {
    q: Mutex<(VecDeque<Arc<End>>, bool)>,
    cv: Condvar,
}

pub struct FakeListener(Arc<Queue>);

impl Listener for FakeListener {
    fn accept(&self) -> io::Result<Arc<dyn Stream>> {
        let mut g = self.0.q.lock().unwrap();
        loop {
            if g.1 {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            if let Some(s) = g.0.pop_front() {
                return Ok(s);
            }
            g = self.0.cv.wait(g).unwrap();
        }
    }
    fn close(&self) {
        self.0.q.lock().unwrap().1 = true;
        self.0.cv.notify_all();
    }
}

pub struct FakeServer {
    address: String,
    allowed: Mutex<Vec<String>>,
    listeners: Mutex<HashMap<u16, Arc<Queue>>>,
    streams: Mutex<Vec<Arc<End>>>,
    closed: Mutex<bool>,
}

impl Server for FakeServer {
    fn listen(&self, port: u16) -> io::Result<Arc<dyn Listener>> {
        let q = Arc::new(Queue::default());
        self.listeners.lock().unwrap().insert(port, q.clone());
        Ok(Arc::new(FakeListener(q)))
    }
    fn start(&self) -> io::Result<()> {
        Ok(())
    }
    fn address(&self) -> io::Result<String> {
        Ok(self.address.clone())
    }
    fn allow(&self, key: &str) -> io::Result<()> {
        self.allowed.lock().unwrap().push(key.into());
        Ok(())
    }
    fn close(&self) {
        *self.closed.lock().unwrap() = true;
        for q in self.listeners.lock().unwrap().values() {
            FakeListener(q.clone()).close();
        }
        for s in self.streams.lock().unwrap().iter() {
            s.close();
        }
    }
}

#[derive(Default)]
pub struct FakeNet {
    servers: Mutex<HashMap<String, Arc<FakeServer>>>,
    counter: AtomicU64,
}

impl FakeNet {
    /// Dials as the device with Tailcat key `key`.
    pub fn dial(&self, address: &str, port: u16, key: &str) -> io::Result<Arc<dyn Stream>> {
        let server = self.servers.lock().unwrap().get(address).cloned().ok_or(io::ErrorKind::NotFound)?;
        if *server.closed.lock().unwrap() {
            return Err(io::ErrorKind::ConnectionRefused.into());
        }
        let allowed = server.allowed.lock().unwrap().clone();
        if !allowed.is_empty() && !allowed.iter().any(|k| k == key) {
            return Err(io::ErrorKind::PermissionDenied.into());
        }
        let q = server.listeners.lock().unwrap().get(&port).cloned().ok_or(io::ErrorKind::ConnectionRefused)?;
        let (client, host) = pair();
        server.streams.lock().unwrap().push(host.clone());
        q.q.lock().unwrap().0.push_back(host);
        q.cv.notify_all();
        Ok(client)
    }

    pub fn server_count_open(&self) -> usize {
        self.servers.lock().unwrap().values().filter(|s| !*s.closed.lock().unwrap()).count()
    }
}

impl Net for FakeNet {
    fn generate_keys(&self) -> io::Result<Keys> {
        let n = self.counter.fetch_add(1, Ordering::SeqCst);
        Ok(Keys {
            private_key: format!("privkey:{n}"),
            public_key: format!("nodekey:{n}"),
            preshared_key: format!("psk:{n}"),
        })
    }

    fn server(&self, config: &ServerConfig) -> io::Result<Arc<dyn Server>> {
        let n = self.counter.fetch_add(1, Ordering::SeqCst);
        // Like Tailcat: the same identity gets the same address.
        let address = match &config.private_key {
            Some(k) => format!("tc-{k}"),
            None => format!("tc-throwaway-{n}"),
        };
        let server = Arc::new(FakeServer {
            address: address.clone(),
            allowed: Mutex::new(config.allowed_clients.clone().unwrap_or_default()),
            listeners: Mutex::default(),
            streams: Mutex::default(),
            closed: Mutex::new(false),
        });
        self.servers.lock().unwrap().insert(address, server.clone());
        Ok(server)
    }

    fn region_of(&self, _: &str) -> Option<i64> {
        Some(1)
    }
}
