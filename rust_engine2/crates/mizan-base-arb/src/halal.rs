//! Gate-5 Halal Pure-Spot Token Whitelist & Cycle Validator for Base Mainnet (`chainId = 8453`).
//!
//! Enforces strict `q_k >= 0` pure-spot compliance matching `SPEC.md` Section 2.2:
//! - Approves ONLY verified Base pure-spot tokens:
//!   `NATIVE_ETH`, `WETH`, `USDC`, `EURC`, `PAXG`, `TAO`, `AERO`, `UNI`, `noice`, `cbBTC`.
//! - Hard-rejects riba/lending governance, interest-bearing assets, LSTs, ETFs, and excluded LP tokens:
//!   `AAVE`, `MORPHO`, `cbETH`, `wstETH`, `VVV` (for LP), `rETH`, `stETH`, `sUSDS`, `aTokens`,
//!   `sUSDe`, `USDY`, `PENDLE`, `GMX`, `SNX`, `DYDX`, `HYPE`, `SPY`, and any unknown token.

use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct HalalTokenInfo {
    pub symbol: &'static str,
    pub address: &'static str,
    pub decimals: u8,
    pub lp_allowed: bool,
    pub max_lp_usd: Option<f64>,
}

/// Verified Base Mainnet (`chainId = 8453`) pure-spot Halal token whitelist (`SPEC.md` Section 2.2).
pub const HALAL_TOKENS: &[HalalTokenInfo] = &[
    HalalTokenInfo {
        symbol: "NATIVE_ETH",
        address: "0x0000000000000000000000000000000000000000",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "WETH",
        address: "0x4200000000000000000000000000000000000006",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "USDC",
        address: "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913",
        decimals: 6,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "EURC",
        address: "0x60a3e35cc302bfa44cb288bc5a4f316fdb1adb42",
        decimals: 6,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "PAXG",
        address: "0xe904aea5e1b110c9174728fa2effc8aed19e98ef",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "TAO",
        address: "0xf3081494b87e8d5fb7960f066e931d1d0e6e3d67",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "AERO",
        address: "0x940181a94a35a4569e4529a3cdfb74e38fd98631",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "UNI",
        address: "0xc3de830ea07524a0761646a6a4e4be0e114a3c83",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: None,
    },
    HalalTokenInfo {
        symbol: "noice",
        address: "0x9cb41fd9dc6891bae8187029461bfaadf6cc0c69",
        decimals: 18,
        lp_allowed: true,
        max_lp_usd: Some(150.0),
    },
    HalalTokenInfo {
        symbol: "cbBTC",
        address: "0xcbb7c0000ab88b473b1f5afd9ef808440eed33bf",
        decimals: 8,
        lp_allowed: true,
        max_lp_usd: None,
    },
];

pub const BASE_ADDR_NATIVE_ETH: &str = "0x0000000000000000000000000000000000000000";
pub const BASE_ADDR_WETH: &str = "0x4200000000000000000000000000000000000006";
pub const BASE_ADDR_USDC: &str = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913";
pub const BASE_ADDR_EURC: &str = "0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42";
pub const BASE_ADDR_PAXG: &str = "0xe904AEA5E1b110c9174728fA2efFc8aeD19E98Ef";
pub const BASE_ADDR_TAO: &str = "0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67";
pub const BASE_ADDR_AERO: &str = "0x940181a94A35A4569E4529A3CDfB74e38FD98631";
pub const BASE_ADDR_UNI: &str = "0xc3De830EA07524a0761646a6a4e4be0e114a3C83";
pub const BASE_ADDR_NOICE: &str = "0x9Cb41FD9dC6891BAe8187029461bfAADF6CC0C69";
pub const BASE_ADDR_CBBTC: &str = "0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf";

pub const BASE_ADDR_AAVE: &str = "0x63706e401c06ac8513145b7687A14804d17f814b";
pub const BASE_ADDR_MORPHO: &str = "0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842";
pub const BASE_ADDR_CBETH: &str = "0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22";
pub const BASE_ADDR_WSTETH: &str = "0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452";
pub const BASE_ADDR_VVV: &str = "0xacfe6019ed1a7dc6f7b508c02d1b04ec88cc21bf";

/// Hard-forbidden Base token addresses (riba lending, LSTs, and excluded LP pools).
pub const HARD_FORBIDDEN_ADDRESSES: &[(&str, &str, &str)] = &[
    ("AAVE", "0x63706e401c06ac8513145b7687a14804d17f814b", "riba lending"),
    ("MORPHO", "0xbaa5cc21fd487b8fcc2f632f3f4e8d37262a0842", "riba lending"),
    ("cbETH", "0x2ae3f1ec7f1f5012cfeab0185bfc7aa3cf0dec22", "liquid staking token"),
    ("wstETH", "0xc1cba3fcea344f92d9239c08c0568f6f2f0ee452", "liquid staking token"),
    ("VVV", "0xacfe6019ed1a7dc6f7b508c02d1b04ec88cc21bf", "excluded omnibus LP (-3.19bp markout)"),
];

/// Hard-forbidden non-halal / non-whitelisted symbols.
pub const HARD_FORBIDDEN_SYMBOLS: &[&str] = &[
    "AAVE", "MORPHO", "CBETH", "WSTETH", "VVV", "RETH", "STETH", "SUSDS", "ATOKENS", "ATOKEN",
    "AUSDC", "AWETH", "SUSDE", "USDY", "PENDLE", "GMX", "SNX", "DYDX", "HYPE", "SPY", "COMP",
    "MKR", "SKY",
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HalalRejection {
    EmptyCycle,
    HardForbidden { token: String, reason: String },
    NotWhitelisted { token: String },
}

impl fmt::Display for HalalRejection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyCycle => write!(f, "empty token cycle"),
            Self::HardForbidden { token, reason } => {
                write!(f, "hard-forbidden token {token} ({reason})")
            }
            Self::NotWhitelisted { token } => {
                write!(f, "token {token} is not in Base Halal pure-spot whitelist")
            }
        }
    }
}

impl std::error::Error for HalalRejection {}

/// Parse a 20-byte hex EVM address (`0x`-prefixed or 40 hex chars).
pub fn parse_eth_address(input: &str) -> Option<[u8; 20]> {
    let trimmed = input.trim();
    let hex_part = trimmed.strip_prefix("0x").or_else(|| trimmed.strip_prefix("0X"))?;
    if hex_part.len() != 40 {
        return None;
    }
    let bytes = hex::decode(hex_part).ok()?;
    let mut out = [0u8; 20];
    out.copy_from_slice(&bytes);
    Some(out)
}

/// Normalize an address into lowercase `0x...` hex if valid.
pub fn normalize_address_hex(input: &str) -> Option<String> {
    parse_eth_address(input).map(|b| format!("0x{}", hex::encode(b)))
}

/// Look up an approved Halal token by either Base Mainnet address or symbol.
pub fn token_info(addr_or_sym: &str) -> Option<&'static HalalTokenInfo> {
    let trimmed = addr_or_sym.trim();
    if let Some(norm) = normalize_address_hex(trimmed) {
        return HALAL_TOKENS.iter().find(|t| t.address == norm);
    }
    let upper = trimmed.to_ascii_uppercase();
    if upper == "ETH" || upper == "NATIVE_ETH" {
        return HALAL_TOKENS.iter().find(|t| t.symbol == "NATIVE_ETH");
    }
    HALAL_TOKENS
        .iter()
        .find(|t| t.symbol.eq_ignore_ascii_case(trimmed))
}

/// Returns `true` iff the token is in the hard-forbidden registry (`AAVE`, `MORPHO`, `cbETH`, `wstETH`, `VVV`, LSTs, riba).
pub fn is_hard_forbidden_token(addr_or_sym: &str) -> bool {
    let trimmed = addr_or_sym.trim();
    if let Some(norm) = normalize_address_hex(trimmed) {
        return HARD_FORBIDDEN_ADDRESSES.iter().any(|(_, a, _)| *a == norm);
    }
    let upper = trimmed.to_ascii_uppercase();
    HARD_FORBIDDEN_SYMBOLS.contains(&upper.as_str())
}

/// Returns `true` iff `addr_or_sym` is on the approved Base pure-spot Halal whitelist (`SPEC.md` Section 2.2)
/// and NOT hard-forbidden.
pub fn is_halal_token(addr_or_sym: &str) -> bool {
    !is_hard_forbidden_token(addr_or_sym) && token_info(addr_or_sym).is_some()
}

/// Returns `true` iff `addr_or_sym` is approved for Omnibus LP pools (explicitly excludes `VVV` and non-halal assets).
pub fn is_halal_lp_token(addr_or_sym: &str) -> bool {
    if is_hard_forbidden_token(addr_or_sym) {
        return false;
    }
    match token_info(addr_or_sym) {
        Some(info) => info.lp_allowed,
        None => false,
    }
}

/// Validate every token in an arbitrage cycle (`A -> B -> ... -> A`) against Gate-5 Halal rules.
pub fn is_halal_cycle(tokens: &[&str]) -> Result<(), HalalRejection> {
    if tokens.is_empty() {
        return Err(HalalRejection::EmptyCycle);
    }
    for &tok in tokens {
        let trimmed = tok.trim();
        if let Some(norm) = normalize_address_hex(trimmed) {
            if let Some((sym, _, reason)) = HARD_FORBIDDEN_ADDRESSES.iter().find(|(_, a, _)| *a == norm) {
                return Err(HalalRejection::HardForbidden {
                    token: format!("{sym} ({norm})"),
                    reason: (*reason).to_string(),
                });
            }
        } else {
            let upper = trimmed.to_ascii_uppercase();
            if HARD_FORBIDDEN_SYMBOLS.contains(&upper.as_str()) {
                return Err(HalalRejection::HardForbidden {
                    token: trimmed.to_string(),
                    reason: "hard-forbidden non-halal/excluded asset".to_string(),
                });
            }
        }
        if token_info(trimmed).is_none() {
            return Err(HalalRejection::NotWhitelisted {
                token: trimmed.to_string(),
            });
        }
    }
    Ok(())
}

/// Returns canonical decimals for an approved Base Halal token.
pub fn token_decimals(addr_or_sym: &str) -> Option<u8> {
    token_info(addr_or_sym).map(|t| t.decimals)
}

/// Returns canonical symbol for an approved Base Halal token.
pub fn token_symbol(addr_or_sym: &str) -> Option<&'static str> {
    token_info(addr_or_sym).map(|t| t.symbol)
}
