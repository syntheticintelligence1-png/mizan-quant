//! 200ms Base Mainnet (`chainId = 8453`) Live Feed:
//! - Primary: WebSocket `eth_subscribe("newHeads")` (`wss://base-rpc.publicnode.com` or `BASE_WS_URL`)
//!   + atomic `Multicall3` (`0xcA11bde05977b3631167028862bE2a173976CA11`) `slot0()`/`liquidity()`/`fee()`.
//! - Automatic Fallback #1: HTTP `eth_blockNumber` + `Multicall3` polling (`200ms` cadence).
//! - Automatic Fallback #2: Deterministic `200ms` Base anchor-pool simulated feed (`--fallback-sim` or RPC failure).

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use ruint::aliases::U256;
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use serde_json::{json, Value};
use url::Url;

use crate::halal::{
    is_halal_cycle, BASE_ADDR_AERO, BASE_ADDR_CBBTC, BASE_ADDR_EURC, BASE_ADDR_NOICE,
    BASE_ADDR_PAXG, BASE_ADDR_TAO, BASE_ADDR_UNI, BASE_ADDR_USDC, BASE_ADDR_WETH,
};
use crate::swap_math::{get_sqrt_ratio_at_tick, PoolQuoteState};

pub const DEFAULT_BASE_WS_URL: &str = "wss://base-rpc.publicnode.com";
pub const DEFAULT_BASE_RPC_URL: &str = "https://base-rpc.publicnode.com";
pub const MULTICALL3_ADDR: &str = "0xcA11bde05977b3631167028862bE2a173976CA11";
pub const BASE_V4_POOL_MANAGER: &str = "0x498581fF718922c3f8e6A244956aF099B2652b2b";
pub const BASE_CADENCE_MS: u64 = 200;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FeedMode {
    WebSocketPrimary,
    HttpPollingFallback,
    SimulatedFallback,
}

impl FeedMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::WebSocketPrimary => "ws_newHeads+multicall3",
            Self::HttpPollingFallback => "http_200ms+multicall3",
            Self::SimulatedFallback => "simulated_200ms_fallback",
        }
    }
}

#[derive(Clone, Debug)]
pub struct BasePoolDescriptor {
    pub label: &'static str,
    pub dex: &'static str,
    pub address: &'static str,
    pub token0: &'static str,
    pub token1: &'static str,
    pub dec0: u8,
    pub dec1: u8,
    pub default_fee_pips: u32,
    pub tick_spacing: i32,
}

/// Verified Base Mainnet anchor pools (`SPEC.md` Section 2.3) plus Halal multi-DEX sibling pools
/// for 2-hop and 3-hop cyclic path solving.
pub fn verified_base_pools() -> Vec<BasePoolDescriptor> {
    let raw = vec![
        // Section 2.3 Verified Anchor Pools:
        BasePoolDescriptor {
            label: "TAO/WETH 30bp (UniV3)",
            dex: "uni_v3",
            address: "0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_TAO,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 3000,
            tick_spacing: 60,
        },
        BasePoolDescriptor {
            label: "TAO/USDC 80bp (AeroCL)",
            dex: "aero_cl",
            address: "0x0b4bdb67D9E755bD8d15328ef809Edf03C28aDB8",
            token0: BASE_ADDR_USDC,
            token1: BASE_ADDR_TAO,
            dec0: 6,
            dec1: 18,
            default_fee_pips: 8000,
            tick_spacing: 200,
        },
        BasePoolDescriptor {
            label: "AERO/WETH 30bp (UniV3)",
            dex: "uni_v3",
            address: "0x3d5D143381916280ff91407FeBEB52f2b60f33Cf",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_AERO,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 3000,
            tick_spacing: 60,
        },
        BasePoolDescriptor {
            label: "UNI/WETH 30bp (UniV3)",
            dex: "uni_v3",
            address: "0xBa4325479cC8BE38255a0F5212dB672C134b1D78",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_UNI,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 3000,
            tick_spacing: 60,
        },
        BasePoolDescriptor {
            label: "noice/WETH 100bp (UniV3)",
            dex: "uni_v3",
            address: "0xeFF7f8Fe083d7a446717B992bf84391253e54789",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_NOICE,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 10000,
            tick_spacing: 200,
        },
        BasePoolDescriptor {
            label: "EURC/USDC 5bp (UniV3)",
            dex: "uni_v3",
            address: "0x7279c08A36333e12c3Fc81747963264c100D66fB",
            token0: BASE_ADDR_EURC,
            token1: BASE_ADDR_USDC,
            dec0: 6,
            dec1: 6,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "PAXG/USDC 5bp (PCSv3)",
            dex: "pcs_v3",
            address: "0x57Db0333fD91E67ebE9B8B21919024f3a297cc2c",
            token0: BASE_ADDR_USDC,
            token1: BASE_ADDR_PAXG,
            dec0: 6,
            dec1: 18,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "WETH/USDC 5bp (UniV3)",
            dex: "uni_v3",
            address: "0xd0b53d9277642d899df5c87a3966a349a798f224",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_USDC,
            dec0: 18,
            dec1: 6,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        // Sibling multi-DEX Base pools for 2-hop / 3-hop cycles:
        BasePoolDescriptor {
            label: "WETH/USDC 1.38bp (AeroCL)",
            dex: "aero_cl",
            address: "0xb2cc224c1c9fee385f8ad6a55b4d94e92359dc59",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_USDC,
            dec0: 18,
            dec1: 6,
            default_fee_pips: 138,
            tick_spacing: 100,
        },
        BasePoolDescriptor {
            label: "WETH/USDC 5bp (PCSv3)",
            dex: "pcs_v3",
            address: "0xb775272e537cc670c65dc852908ad47015244eaf",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_USDC,
            dec0: 18,
            dec1: 6,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "AERO/WETH 30bp (AeroCL)",
            dex: "aero_cl",
            address: "0x82321f3beb69f503380d6b233857d5c43562e2d0",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_AERO,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 3000,
            tick_spacing: 200,
        },
        BasePoolDescriptor {
            label: "AERO/WETH 5bp (PCSv3)",
            dex: "pcs_v3",
            address: "0x20cb8f872ae894f7c9e32e621c186e5afce82fd0",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_AERO,
            dec0: 18,
            dec1: 18,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "AERO/USDC 5bp (UniV3)",
            dex: "uni_v3",
            address: "0xe5b5f522e98b5a2baae212d4da66b865b781db97",
            token0: BASE_ADDR_USDC,
            token1: BASE_ADDR_AERO,
            dec0: 6,
            dec1: 18,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "EURC/USDC 0.7bp (AeroCL)",
            dex: "aero_cl",
            address: "0xc5e51044eb7318950b1afb044fccfb25782c48c1",
            token0: BASE_ADDR_EURC,
            token1: BASE_ADDR_USDC,
            dec0: 6,
            dec1: 6,
            default_fee_pips: 70,
            tick_spacing: 1,
        },
        BasePoolDescriptor {
            label: "cbBTC/WETH 5bp (PCSv3)",
            dex: "pcs_v3",
            address: "0xd974d59e30054cf1abeded0c9947b0d8baf90029",
            token0: BASE_ADDR_WETH,
            token1: BASE_ADDR_CBBTC,
            dec0: 18,
            dec1: 8,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
        BasePoolDescriptor {
            label: "cbBTC/USDC 5bp (UniV3)",
            dex: "uni_v3",
            address: "0xfbb6eed8e7aa03b138556eedaf5d271a5e1e43ef",
            token0: BASE_ADDR_USDC,
            token1: BASE_ADDR_CBBTC,
            dec0: 6,
            dec1: 8,
            default_fee_pips: 500,
            tick_spacing: 10,
        },
    ];

    // Enforce Gate-5 Halal whitelist on every configured pool.
    raw.into_iter()
        .filter(|p| is_halal_cycle(&[p.token0, p.token1]).is_ok())
        .collect()
}

#[derive(Clone, Debug)]
pub struct BaseFeedTick {
    pub tick_idx: u64,
    pub block_number: u64,
    pub base_fee_wei: u128,
    pub timestamp_sec: u64,
    pub mode: FeedMode,
    pub ws_head_received: bool,
    pub pools: Vec<PoolQuoteState>,
}

// ---------------------------------------------------------------------------
// Multicall3 (`tryBlockAndAggregate`) Payload Builder & Decoder
// ---------------------------------------------------------------------------

fn encode_mc3_call(addr_hex: &str, sel_hex: &str) -> String {
    let clean = addr_hex.trim_start_matches("0x").to_ascii_lowercase();
    format!(
        "{clean:0>64}{:0>64}{:0>64}{sel_hex:0<64}",
        format!("{:x}", 64u64),
        format!("{:x}", 4u64)
    )
}

/// Build `Multicall3.tryBlockAndAggregate(false, [(pool, slot0()), (pool, liquidity()), (pool, fee())...])`.
pub fn build_mc3_payload(pools: &[BasePoolDescriptor]) -> String {
    let mut calls = Vec::with_capacity(pools.len() * 3);
    for p in pools {
        calls.push(encode_mc3_call(p.address, "3850c7bd")); // slot0()
        calls.push(encode_mc3_call(p.address, "1a686502")); // liquidity()
        calls.push(encode_mc3_call(p.address, "ddca3f43")); // fee()
    }
    let n = calls.len();
    let mut data = String::with_capacity(10 + (3 + n) * 64 + n * 256);
    data.push_str("0x399542e9"); // tryBlockAndAggregate(bool,(address,bytes)[])
    data.push_str(&format!("{:0>64}", "0")); // requireSuccess = false
    data.push_str(&format!("{:0>64}", format!("{:x}", 64u64)));
    data.push_str(&format!("{:0>64}", format!("{:x}", n)));
    for i in 0..n {
        let off = n * 32 + i * 128;
        data.push_str(&format!("{:0>64}", format!("{:x}", off)));
    }
    for c in calls {
        data.push_str(&c);
    }
    data
}

fn read_u256_usize(buf: &[u8], byte_off: usize) -> usize {
    if byte_off + 32 > buf.len() {
        return 0;
    }
    u64::from_be_bytes(buf[byte_off + 24..byte_off + 32].try_into().unwrap_or([0; 8])) as usize
}

fn read_u256_be(buf: &[u8], byte_off: usize) -> U256 {
    if byte_off + 32 > buf.len() {
        return U256::ZERO;
    }
    U256::from_be_slice(&buf[byte_off..byte_off + 32])
}

fn read_u128_be(buf: &[u8], byte_off: usize) -> u128 {
    if byte_off + 32 > buf.len() {
        return 0;
    }
    u128::from_be_bytes(buf[byte_off + 16..byte_off + 32].try_into().unwrap_or([0; 16]))
}

fn read_i24_from_word(buf: &[u8], byte_off: usize) -> i32 {
    if byte_off + 32 > buf.len() {
        return 0;
    }
    i32::from_be_bytes([
        buf[byte_off + 28],
        buf[byte_off + 29],
        buf[byte_off + 30],
        buf[byte_off + 31],
    ])
}

/// Decode `Multicall3.tryBlockAndAggregate` bytes, supporting both 7-word UniV3/PCSv3 `slot0()`
/// and 6-word AeroCL `slot0()`.
pub fn decode_mc3_response(
    pools: &[BasePoolDescriptor],
    raw: &[u8],
) -> Result<(u64, Vec<PoolQuoteState>), String> {
    if raw.len() < 128 {
        return Err("mc3 short return".to_string());
    }
    let block_num = read_u256_usize(raw, 0) as u64;
    let arr_off = read_u256_usize(raw, 64);
    if arr_off + 32 > raw.len() {
        return Err("mc3 malformed array offset".to_string());
    }
    let arr_len = read_u256_usize(raw, arr_off);
    let elem_table = arr_off + 32;

    let mut out = Vec::with_capacity(pools.len());
    for (idx, cfg) in pools.iter().enumerate() {
        let base_i = idx * 3;
        if base_i + 2 >= arr_len {
            break;
        }
        let mut items: [(&[u8], bool); 3] = [(&[], false); 3];
        for k in 0..3 {
            let rel_off = read_u256_usize(raw, elem_table + (base_i + k) * 32);
            let st_off = elem_table + rel_off;
            if st_off + 64 > raw.len() {
                continue;
            }
            let ok = read_u256_usize(raw, st_off) == 1;
            let bytes_rel = read_u256_usize(raw, st_off + 32);
            let b_off = st_off + bytes_rel;
            let b_len = read_u256_usize(raw, b_off);
            if ok && b_off + 32 + b_len <= raw.len() {
                items[k] = (&raw[b_off + 32..b_off + 32 + b_len], true);
            }
        }
        // AeroCL returns 6 words (192 bytes) for slot0(); UniV3/PCSv3 returns 7 words (224 bytes).
        if !items[0].1 || !items[1].1 || items[0].0.len() < 64 || items[1].0.len() < 32 {
            continue;
        }
        let sqrt_p = read_u256_be(items[0].0, 0);
        let tick = read_i24_from_word(items[0].0, 32);
        let liq = read_u128_be(items[1].0, 0);
        let fee_pips = if items[2].1 && items[2].0.len() >= 32 {
            let f = read_u128_be(items[2].0, 0) as u32;
            if f > 0 && f <= 100_000 {
                f
            } else {
                cfg.default_fee_pips
            }
        } else {
            cfg.default_fee_pips
        };
        if sqrt_p.is_zero() || liq == 0 {
            continue;
        }
        out.push(PoolQuoteState {
            label: cfg.label.to_string(),
            dex: cfg.dex.to_string(),
            address: cfg.address.to_string(),
            token0: cfg.token0.to_string(),
            token1: cfg.token1.to_string(),
            dec0: cfg.dec0,
            dec1: cfg.dec1,
            sqrt_price_x96: sqrt_p,
            tick,
            tick_spacing: cfg.tick_spacing,
            liquidity: liq,
            fee_pips,
            is_v4: false,
            hooks: "0x0000000000000000000000000000000000000000".to_string(),
        });
    }
    Ok((block_num, out))
}

// ---------------------------------------------------------------------------
// Minimal Pure-Rust SHA-1 + Base64 + RFC 6455 WebSocket Client (`wss://` / `ws://`)
// ---------------------------------------------------------------------------

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x67452301;
    let mut h1: u32 = 0xEFCDAB89;
    let mut h2: u32 = 0x98BADCFE;
    let mut h3: u32 = 0x10325476;
    let mut h4: u32 = 0xC3D2E1F0;

    let bit_len = (data.len() as u64) * 8;
    let mut msg = data.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(w[i]);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

enum WsTransport {
    Plain(TcpStream),
    Tls(StreamOwned<ClientConnection, TcpStream>),
}

impl WsTransport {
    fn set_read_timeout(&self, dur: Option<Duration>) -> std::io::Result<()> {
        match self {
            Self::Plain(s) => s.set_read_timeout(dur),
            Self::Tls(s) => s.sock.set_read_timeout(dur),
        }
    }
}

impl Read for WsTransport {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::Plain(s) => s.read(buf),
            Self::Tls(s) => s.read(buf),
        }
    }
}

impl Write for WsTransport {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            Self::Plain(s) => s.write(buf),
            Self::Tls(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            Self::Plain(s) => s.flush(),
            Self::Tls(s) => s.flush(),
        }
    }
}

struct SimpleWsClient {
    stream: WsTransport,
}

impl SimpleWsClient {
    fn connect(ws_url: &str, timeout: Duration) -> Result<Self, String> {
        let parsed = Url::parse(ws_url).map_err(|e| format!("invalid ws url {ws_url}: {e}"))?;
        let scheme = parsed.scheme();
        if scheme != "wss" && scheme != "ws" {
            return Err(format!("unsupported ws scheme: {scheme}"));
        }
        let host = parsed
            .host_str()
            .ok_or_else(|| "ws url missing host".to_string())?
            .to_string();
        let port = parsed
            .port_or_known_default()
            .ok_or_else(|| "ws url missing port".to_string())?;
        let path = if parsed.query().is_some() {
            format!("{}?{}", parsed.path(), parsed.query().unwrap())
        } else if parsed.path().is_empty() {
            "/".to_string()
        } else {
            parsed.path().to_string()
        };

        let addr = format!("{host}:{port}")
            .to_socket_addrs()
            .map_err(|e| format!("dns resolve {host}:{port}: {e}"))?
            .next()
            .ok_or_else(|| format!("no socket addr for {host}:{port}"))?;

        let tcp = TcpStream::connect_timeout(&addr, timeout)
            .map_err(|e| format!("tcp connect {host}:{port}: {e}"))?;
        let _ = tcp.set_read_timeout(Some(timeout));
        let _ = tcp.set_write_timeout(Some(timeout));

        let mut transport = if scheme == "wss" {
            let mut roots = RootCertStore::empty();
            roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
            let cfg = ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth();
            let server_name = ServerName::try_from(host.clone())
                .map_err(|e| format!("invalid tls server name {host}: {e}"))?;
            let conn = ClientConnection::new(Arc::new(cfg), server_name)
                .map_err(|e| format!("tls init {host}: {e}"))?;
            WsTransport::Tls(StreamOwned::new(conn, tcp))
        } else {
            WsTransport::Plain(tcp)
        };

        let key_seed = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
            .to_le_bytes();
        let ws_key = base64_encode(&key_seed);
        let expected_accept = base64_encode(&sha1_digest(
            format!("{ws_key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes(),
        ));

        let req = format!(
            "GET {path} HTTP/1.1\r\n\
             Host: {host}:{port}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: {ws_key}\r\n\
             Sec-WebSocket-Version: 13\r\n\
             User-Agent: mizan-base-arb/0.1\r\n\r\n"
        );
        transport
            .write_all(req.as_bytes())
            .map_err(|e| format!("ws handshake write: {e}"))?;
        transport
            .flush()
            .map_err(|e| format!("ws handshake flush: {e}"))?;

        let mut reader = BufReader::new(&mut transport);
        let mut status_line = String::new();
        reader
            .read_line(&mut status_line)
            .map_err(|e| format!("ws handshake status read: {e}"))?;
        if !status_line.contains("101") {
            return Err(format!("ws upgrade rejected: {}", status_line.trim()));
        }
        let mut accept_ok = false;
        loop {
            let mut line = String::new();
            reader
                .read_line(&mut line)
                .map_err(|e| format!("ws handshake header read: {e}"))?;
            if line == "\r\n" || line.is_empty() {
                break;
            }
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("sec-websocket-accept")
                    && v.trim() == expected_accept
                {
                    accept_ok = true;
                }
            }
        }
        if !accept_ok {
            return Err("ws Sec-WebSocket-Accept mismatch".to_string());
        }
        // Notice BufReader may have buffered bytes? Server shouldn't send frames before subscription,
        // and we switch read timeout to 200ms cadence.
        drop(reader);
        let _ = transport.set_read_timeout(Some(Duration::from_millis(BASE_CADENCE_MS)));
        Ok(Self { stream: transport })
    }

    fn send_frame(&mut self, opcode: u8, payload: &[u8]) -> Result<(), String> {
        let mut frame = Vec::with_capacity(payload.len() + 14);
        frame.push(0x80 | (opcode & 0x0f)); // FIN + opcode
        let mask_bit = 0x80u8;
        if payload.len() < 126 {
            frame.push(mask_bit | (payload.len() as u8));
        } else if payload.len() <= 65535 {
            frame.push(mask_bit | 126);
            frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
        } else {
            frame.push(mask_bit | 127);
            frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
        }
        let mask = [0x37u8, 0xfa, 0x21, 0x3d];
        frame.extend_from_slice(&mask);
        for (i, &b) in payload.iter().enumerate() {
            frame.push(b ^ mask[i % 4]);
        }
        self.stream
            .write_all(&frame)
            .map_err(|e| format!("ws write frame: {e}"))?;
        self.stream.flush().map_err(|e| format!("ws flush: {e}"))
    }

    fn send_text(&mut self, text: &str) -> Result<(), String> {
        self.send_frame(0x1, text.as_bytes())
    }

    /// Reads one WebSocket text message, returning `Ok(None)` on read timeout (`WouldBlock`/`TimedOut`).
    fn read_text_nonfatal_timeout(&mut self) -> Result<Option<String>, String> {
        loop {
            let mut hdr = [0u8; 2];
            match self.stream.read_exact(&mut hdr) {
                Ok(()) => {}
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    return Ok(None);
                }
                Err(e) => return Err(format!("ws header read: {e}")),
            }

            let opcode = hdr[0] & 0x0f;
            let masked = (hdr[1] & 0x80) != 0;
            let mut len = (hdr[1] & 0x7f) as u64;
            if len == 126 {
                let mut ext = [0u8; 2];
                self.stream
                    .read_exact(&mut ext)
                    .map_err(|e| format!("ws len16 read: {e}"))?;
                len = u16::from_be_bytes(ext) as u64;
            } else if len == 127 {
                let mut ext = [0u8; 8];
                self.stream
                    .read_exact(&mut ext)
                    .map_err(|e| format!("ws len64 read: {e}"))?;
                len = u64::from_be_bytes(ext);
            }
            if len > 4 * 1024 * 1024 {
                return Err("ws frame exceeds 4MB limit".to_string());
            }
            let mask_key = if masked {
                let mut m = [0u8; 4];
                self.stream
                    .read_exact(&mut m)
                    .map_err(|e| format!("ws mask read: {e}"))?;
                Some(m)
            } else {
                None
            };
            let mut payload = vec![0u8; len as usize];
            if len > 0 {
                self.stream
                    .read_exact(&mut payload)
                    .map_err(|e| format!("ws payload read: {e}"))?;
            }
            if let Some(m) = mask_key {
                for (i, b) in payload.iter_mut().enumerate() {
                    *b ^= m[i % 4];
                }
            }

            match opcode {
                0x1 => {
                    let s = String::from_utf8(payload)
                        .map_err(|e| format!("ws invalid utf8: {e}"))?;
                    return Ok(Some(s));
                }
                0x8 => return Err("ws closed by peer".to_string()),
                0x9 => {
                    let _ = self.send_frame(0xA, &payload);
                }
                0xA => {} // pong
                _ => {}
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Base Feed Stream (WS Primary -> HTTP 200ms Fallback -> Simulated Fallback)
// ---------------------------------------------------------------------------

pub struct BaseFeedStream {
    pub ws_url: String,
    pub rpc_url: String,
    pub mode: FeedMode,
    pub descriptors: Vec<BasePoolDescriptor>,
    mc3_payload: String,
    agent: ureq::Agent,
    ws: Option<SimpleWsClient>,
    tick_counter: u64,
    sim_block: u64,
    last_block: u64,
    last_base_fee_wei: u128,
    http_errors: u32,
}

fn post_json_rpc(agent: &ureq::Agent, url: &str, body: &Value) -> Result<Value, String> {
    let resp = agent
        .post(url)
        .set("Content-Type", "application/json")
        .set("User-Agent", "mizan-base-arb/0.1")
        .send_json(body.clone())
        .map_err(|e| format!("http post {url}: {e}"))?;
    let val = resp
        .into_json::<Value>()
        .map_err(|e| format!("json decode {url}: {e}"))?;
    if let Some(err) = val.get("error") {
        if val.get("result").is_none() {
            return Err(format!("rpc error from {url}: {err}"));
        }
    }
    Ok(val)
}

fn parse_hex_u64(s: &str) -> u64 {
    let t = s.trim_start_matches("0x");
    if t.is_empty() {
        0
    } else {
        u64::from_str_radix(t, 16).unwrap_or(0)
    }
}

fn parse_hex_u128(s: &str) -> u128 {
    let t = s.trim_start_matches("0x");
    if t.is_empty() {
        0
    } else {
        u128::from_str_radix(t, 16).unwrap_or(0)
    }
}

fn now_sec() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

impl BaseFeedStream {
    pub fn connect(ws_url: String, rpc_url: String, force_sim: bool) -> Self {
        let descriptors = verified_base_pools();
        let mc3_payload = build_mc3_payload(&descriptors);
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(4))
            .timeout_read(Duration::from_secs(5))
            .build();

        let (mode, ws) = if force_sim {
            (FeedMode::SimulatedFallback, None)
        } else {
            match SimpleWsClient::connect(&ws_url, Duration::from_secs(4)) {
                Ok(mut client) => {
                    let sub_req = json!({
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "eth_subscribe",
                        "params": ["newHeads"]
                    });
                    if client.send_text(&sub_req.to_string()).is_ok() {
                        (FeedMode::WebSocketPrimary, Some(client))
                    } else {
                        (FeedMode::HttpPollingFallback, None)
                    }
                }
                Err(e) => {
                    eprintln!("[feed warn] WS connect failed ({e}); falling back to 200ms HTTP Multicall3");
                    (FeedMode::HttpPollingFallback, None)
                }
            }
        };

        Self {
            ws_url,
            rpc_url,
            mode,
            descriptors,
            mc3_payload,
            agent,
            ws,
            tick_counter: 0,
            sim_block: 77_364_133,
            last_block: 0,
            last_base_fee_wei: 6_000_000, // 0.006 gwei canonical Base Denim baseFee
            http_errors: 0,
        }
    }

    fn fetch_multicall_http(&mut self) -> Result<(u64, u128, Vec<PoolQuoteState>), String> {
        let res = post_json_rpc(
            &self.agent,
            &self.rpc_url,
            &json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "eth_call",
                "params": [{"to": MULTICALL3_ADDR, "data": self.mc3_payload}, "latest"]
            }),
        )?;
        let hex_str = res["result"]
            .as_str()
            .ok_or_else(|| format!("mc3 missing result: {res}"))?
            .trim_start_matches("0x");
        let raw = hex::decode(hex_str).map_err(|e| format!("mc3 hex err: {e}"))?;
        let (blk, states) = decode_mc3_response(&self.descriptors, &raw)?;
        if states.is_empty() {
            return Err("mc3 decoded zero live pools".to_string());
        }

        // Refresh baseFeePerGas when block advances (or on first read)
        if blk > self.last_block || self.last_base_fee_wei == 0 {
            if let Ok(blk_res) = post_json_rpc(
                &self.agent,
                &self.rpc_url,
                &json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "eth_getBlockByNumber",
                    "params": [format!("0x{blk:x}"), false]
                }),
            ) {
                let bf = parse_hex_u128(
                    blk_res["result"]["baseFeePerGas"]
                        .as_str()
                        .unwrap_or("0x5b8d80"),
                );
                if bf > 0 {
                    self.last_base_fee_wei = bf;
                }
            }
        }
        Ok((blk, self.last_base_fee_wei, states))
    }

    fn simulated_tick_snapshot(&mut self, tick_idx: u64) -> BaseFeedTick {
        self.sim_block += 1;
        // Deterministic realistic Base Mainnet ticks & liquidity across anchor + sibling pools.
        // On even ticks, introduce a small inter-DEX price dislocation (e.g. +18 bps on AeroCL vs UniV3)
        // so `--shadow --fallback-sim` exercises profitable exact SwapMath 2-hop/3-hop cycles too.
        let arb_shift = if tick_idx % 2 == 0 { 22 } else { 0 };
        let weth_usdc_tick = -202_840 + (tick_idx as i32 % 3) * 2; // ~$1,556 ETH/USDC
        let aero_weth_tick = -72_500;
        let tao_weth_tick = -21_000;

        let mut pools = Vec::with_capacity(self.descriptors.len());
        for d in &self.descriptors {
            let (tick, liq) = match d.label {
                "WETH/USDC 5bp (UniV3)" => (weth_usdc_tick, 8_500_000_000_000_000_000u128),
                "WETH/USDC 1.38bp (AeroCL)" => (weth_usdc_tick + arb_shift, 4_200_000_000_000_000_000u128),
                "WETH/USDC 5bp (PCSv3)" => (weth_usdc_tick - 2, 2_600_000_000_000_000_000u128),
                "TAO/WETH 30bp (UniV3)" => (tao_weth_tick, 650_000_000_000_000_000_000u128),
                "TAO/USDC 80bp (AeroCL)" => (
                    tao_weth_tick - weth_usdc_tick + arb_shift,
                    120_000_000_000_000_000u128,
                ),
                "AERO/WETH 30bp (UniV3)" => (aero_weth_tick, 2_400_000_000_000_000_000_000u128),
                "AERO/WETH 30bp (AeroCL)" => (aero_weth_tick, 900_000_000_000_000_000_000u128),
                "AERO/WETH 5bp (PCSv3)" => (aero_weth_tick - arb_shift, 1_100_000_000_000_000_000_000u128),
                "AERO/USDC 5bp (UniV3)" => (
                    276_320 + aero_weth_tick - weth_usdc_tick,
                    400_000_000_000_000_000u128,
                ),
                "UNI/WETH 30bp (UniV3)" => (-58_400, 1_250_000_000_000_000_000_000u128),
                "noice/WETH 100bp (UniV3)" => (-124_000, 80_000_000_000_000_000_000u128),
                "EURC/USDC 5bp (UniV3)" => (850, 9_500_000_000_000_000u128),
                "EURC/USDC 0.7bp (AeroCL)" => (850 + (arb_shift / 2), 3_200_000_000_000_000u128),
                "PAXG/USDC 5bp (PCSv3)" => (-198_200, 2_100_000_000_000_000_000u128),
                "cbBTC/WETH 5bp (PCSv3)" => (-269_690, 350_000_000_000_000_000u128),
                "cbBTC/USDC 5bp (UniV3)" => (-66_850, 1_400_000_000_000_000u128),
                _ => (0, 1_000_000_000_000_000_000u128),
            };
            let sqrt_p = get_sqrt_ratio_at_tick(tick).unwrap_or(U256::from(1u128 << 96));
            pools.push(PoolQuoteState {
                label: d.label.to_string(),
                dex: d.dex.to_string(),
                address: d.address.to_string(),
                token0: d.token0.to_string(),
                token1: d.token1.to_string(),
                dec0: d.dec0,
                dec1: d.dec1,
                sqrt_price_x96: sqrt_p,
                tick,
                tick_spacing: d.tick_spacing,
                liquidity: liq,
                fee_pips: d.default_fee_pips,
                is_v4: false,
                hooks: "0x0000000000000000000000000000000000000000".to_string(),
            });
        }
        BaseFeedTick {
            tick_idx,
            block_number: self.sim_block,
            base_fee_wei: 6_000_000,
            timestamp_sec: now_sec(),
            mode: FeedMode::SimulatedFallback,
            ws_head_received: false,
            pools,
        }
    }

    pub fn next_tick(&mut self) -> BaseFeedTick {
        let loop_t0 = Instant::now();
        self.tick_counter += 1;
        let idx = self.tick_counter;

        if self.mode == FeedMode::SimulatedFallback {
            thread::sleep(Duration::from_millis(20));
            return self.simulated_tick_snapshot(idx);
        }

        let mut ws_head = false;
        if self.mode == FeedMode::WebSocketPrimary {
            if let Some(ws) = self.ws.as_mut() {
                // Drain up to a few queued frames within the 200ms window
                for _ in 0..4 {
                    match ws.read_text_nonfatal_timeout() {
                        Ok(Some(msg)) => {
                            if let Ok(v) = serde_json::from_str::<Value>(&msg) {
                                if v["method"] == "eth_subscription" {
                                    let res = &v["params"]["result"];
                                    let b = parse_hex_u64(res["number"].as_str().unwrap_or("0x0"));
                                    let bf = parse_hex_u128(
                                        res["baseFeePerGas"].as_str().unwrap_or("0x0"),
                                    );
                                    if b > 0 {
                                        self.last_block = b;
                                        ws_head = true;
                                    }
                                    if bf > 0 {
                                        self.last_base_fee_wei = bf;
                                    }
                                    break;
                                }
                            }
                        }
                        Ok(None) => break, // 200ms read timeout reached cleanly
                        Err(e) => {
                            eprintln!(
                                "[feed warn] WS stream interrupted ({e}); falling back to 200ms HTTP Multicall3"
                            );
                            self.ws = None;
                            self.mode = FeedMode::HttpPollingFallback;
                            break;
                        }
                    }
                }
            } else {
                self.mode = FeedMode::HttpPollingFallback;
            }
        }

        match self.fetch_multicall_http() {
            Ok((blk, bf, pools)) => {
                self.http_errors = 0;
                self.last_block = self.last_block.max(blk);
                let spent = loop_t0.elapsed();
                let target = Duration::from_millis(BASE_CADENCE_MS);
                if !ws_head && spent < target {
                    thread::sleep(target - spent);
                }
                BaseFeedTick {
                    tick_idx: idx,
                    block_number: self.last_block,
                    base_fee_wei: bf,
                    timestamp_sec: now_sec(),
                    mode: self.mode,
                    ws_head_received: ws_head,
                    pools,
                }
            }
            Err(e) => {
                self.http_errors += 1;
                eprintln!("[feed warn] Multicall3 RPC error ({e}); switching to deterministic sim fallback");
                if self.http_errors >= 1 {
                    self.mode = FeedMode::SimulatedFallback;
                    self.ws = None;
                }
                self.simulated_tick_snapshot(idx)
            }
        }
    }
}
