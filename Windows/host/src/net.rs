// SPDX-License-Identifier: Apache-2.0
//! The network the engine runs on: Tailcat in the app, an in-memory fake in tests.

use open0_proto::wire::{self, Frame, FrameDecoder, MessageType};
use open0_tailcat as tc;
use serde::Serialize;
use std::io;
use std::sync::{Arc, Mutex};

pub use tc::{Keys, ServerConfig};

pub trait Stream: Send + Sync {
    /// 0 at end of stream.
    fn read(&self, buf: &mut [u8]) -> io::Result<usize>;
    fn write_all(&self, data: &[u8]) -> io::Result<()>;
    /// Interrupts blocked reads and writes.
    fn close(&self);
}

pub trait Listener: Send + Sync {
    fn accept(&self) -> io::Result<Arc<dyn Stream>>;
    fn close(&self);
}

pub trait Server: Send + Sync {
    fn listen(&self, port: u16) -> io::Result<Arc<dyn Listener>>;
    /// Blocks until the server is registered with its relay.
    fn start(&self) -> io::Result<()>;
    fn address(&self) -> io::Result<String>;
    fn allow(&self, public_key: &str) -> io::Result<()>;
    /// Closes listeners and every accepted stream.
    fn close(&self);
}

pub trait Net: Send + Sync {
    fn generate_keys(&self) -> io::Result<Keys>;
    fn server(&self, config: &ServerConfig) -> io::Result<Arc<dyn Server>>;
    /// The relay region an address encodes, to pin it.
    fn region_of(&self, address: &str) -> Option<i64>;
}

// MARK: Tailcat

pub struct Tailcat;

impl Stream for tc::Conn {
    fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        Ok(tc::Conn::read(self, buf)?)
    }
    fn write_all(&self, data: &[u8]) -> io::Result<()> {
        Ok(tc::Conn::write_all(self, data)?)
    }
    fn close(&self) {
        // Tell the peer first: a plain close leaves it waiting for its own timeout.
        let _ = tc::Conn::close_write(self);
        tc::Conn::close(self)
    }
}

impl Listener for tc::Listener {
    fn accept(&self) -> io::Result<Arc<dyn Stream>> {
        Ok(Arc::new(tc::Listener::accept(self)?))
    }
    fn close(&self) {
        tc::Listener::close(self)
    }
}

impl Server for tc::Server {
    fn listen(&self, port: u16) -> io::Result<Arc<dyn Listener>> {
        Ok(Arc::new(tc::Server::listen(self, port)?))
    }
    fn start(&self) -> io::Result<()> {
        Ok(tc::Server::start(self)?)
    }
    fn address(&self) -> io::Result<String> {
        Ok(tc::Server::address(self)?)
    }
    fn allow(&self, public_key: &str) -> io::Result<()> {
        Ok(tc::Server::allow(self, public_key)?)
    }
    fn close(&self) {
        tc::Server::close(self)
    }
}

impl Net for Tailcat {
    fn generate_keys(&self) -> io::Result<Keys> {
        Ok(tc::generate_keys()?)
    }
    fn server(&self, config: &ServerConfig) -> io::Result<Arc<dyn Server>> {
        Ok(Arc::new(tc::Server::new(config)?))
    }
    fn region_of(&self, address: &str) -> Option<i64> {
        tc::parse_address(address).ok()?.get("region_id")?.as_i64()
    }
}

// MARK: Framed messages on a stream

/// Reads frames. One per stream, on its reading thread.
pub struct FrameReader {
    stream: Arc<dyn Stream>,
    decoder: FrameDecoder,
    buf: Vec<u8>,
}

impl FrameReader {
    pub fn new(stream: Arc<dyn Stream>, limit: usize) -> Self {
        Self { stream, decoder: FrameDecoder::new(limit), buf: vec![0; 64 * 1024] }
    }

    pub fn set_limit(&mut self, limit: usize) {
        self.decoder.limit = limit;
    }

    /// The next frame, or `None` at end of stream.
    pub fn next_frame(&mut self) -> io::Result<Option<Frame>> {
        loop {
            if let Some(f) = self.decoder.next_frame().map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))? {
                return Ok(Some(f));
            }
            let n = self.stream.read(&mut self.buf)?;
            if n == 0 {
                return Ok(None);
            }
            self.decoder.append(&self.buf[..n]);
        }
    }
}

/// Writes frames from any thread, one at a time.
#[derive(Clone)]
pub struct Sender {
    stream: Arc<dyn Stream>,
    lock: Arc<Mutex<()>>,
}

impl Sender {
    pub fn new(stream: Arc<dyn Stream>) -> Self {
        Self { stream, lock: Arc::new(Mutex::new(())) }
    }

    pub fn send(&self, kind: MessageType, payload: &[u8]) -> io::Result<()> {
        let bytes = wire::encode(kind, payload);
        let _g = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        self.stream.write_all(&bytes)
    }

    pub fn send_json<T: Serialize>(&self, kind: MessageType, value: &T) -> io::Result<()> {
        self.send(kind, &serde_json::to_vec(value).expect("JSON"))
    }

    pub fn close(&self) {
        self.stream.close();
    }
}
