//! Exact Integer Q64.96 Uniswap v3/v4 `SwapMath` + Cyclic Path Solver & Hook Fee Integration.
//!
//! All core pricing, liquidity, and swap-step calculations use exact 256-bit / 512-bit integer
//! arithmetic (`ruint::aliases::{U256, U512}`) matching Uniswap v3/v4 `FullMath.sol`,
//! `SqrtPriceMath.sol`, `TickMath.sol`, and `SwapMath.sol` with zero float approximations.
//!
//! Also includes:
//! - Lifted Base/ETH dynamic hook fee evaluators (`eval_base_zora_v4_fee_ppm`,
//!   `eval_eth_launch_hook_fee_ppm`, `eval_eth_launch_hook_net_swap`).
//! - Exact integer 2-hop and 3-hop cyclic arbitrage evaluator & discrete optimizer.
//! - Integration bridge to `mizan_engine2_bnb::solve_hook_mode_bnb` for global multi-venue splits.

use std::fmt;

use mizan_engine2_bnb::{solve_hook_mode_bnb, PoolSpec, ShockInput, MAX_POOLS};
use ruint::aliases::{U256, U512};

pub const MAX_FEE_PIPS: u32 = 1_000_000;
pub const MIN_TICK: i32 = -887_272;
pub const MAX_TICK: i32 = 887_272;

#[inline]
pub fn q96() -> U256 {
    U256::from(1u128 << 96)
}

#[inline]
pub fn min_sqrt_price_x96() -> U256 {
    U256::from(4_295_128_739u128)
}

#[inline]
pub fn min_sqrt_price_plus_1() -> U256 {
    U256::from(4_295_128_740u128)
}

#[inline]
pub fn max_sqrt_price_x96() -> U256 {
    U256::from_str_radix("1461446703485210103287273052203988822378723970342", 10)
        .expect("valid MAX_SQRT_PRICE")
}

#[inline]
pub fn max_sqrt_price_minus_1() -> U256 {
    U256::from_str_radix("1461446703485210103287273052203988822378723970341", 10)
        .expect("valid MAX_SQRT_PRICE_MINUS_1")
}

#[inline]
fn max_u160() -> U256 {
    (U256::from(1u8) << 160) - U256::from(1u8)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SwapMathError {
    DivisionByZero,
    Overflow,
    InvalidSqrtPrice,
    InvalidTick,
    InvalidFeePips,
    InsufficientLiquidity,
    ZeroLiquidity,
    InvalidCycle(&'static str),
}

impl fmt::Display for SwapMathError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::DivisionByZero => write!(f, "division by zero"),
            Self::Overflow => write!(f, "256-bit arithmetic overflow"),
            Self::InvalidSqrtPrice => write!(f, "invalid sqrtPriceX96"),
            Self::InvalidTick => write!(f, "tick out of bounds [-887272, 887272]"),
            Self::InvalidFeePips => write!(f, "fee_pips exceeds 1_000_000"),
            Self::InsufficientLiquidity => write!(f, "insufficient liquidity for target delta"),
            Self::ZeroLiquidity => write!(f, "pool has zero active liquidity"),
            Self::InvalidCycle(msg) => write!(f, "invalid cycle: {msg}"),
        }
    }
}

impl std::error::Error for SwapMathError {}

/// Exact full-precision `(a * b) / denominator` using 512-bit intermediate product.
#[inline]
pub fn mul_div(a: U256, b: U256, denominator: U256) -> Result<U256, SwapMathError> {
    if denominator.is_zero() {
        return Err(SwapMathError::DivisionByZero);
    }
    let prod = U512::from(a) * U512::from(b);
    let (q, _) = prod.div_rem(U512::from(denominator));
    if q > U512::from(U256::MAX) {
        return Err(SwapMathError::Overflow);
    }
    Ok(U256::from_limbs_slice(&q.as_limbs()[..4]))
}

/// Exact full-precision `ceil((a * b) / denominator)` using 512-bit intermediate product.
#[inline]
pub fn mul_div_rounding_up(a: U256, b: U256, denominator: U256) -> Result<U256, SwapMathError> {
    if denominator.is_zero() {
        return Err(SwapMathError::DivisionByZero);
    }
    let prod = U512::from(a) * U512::from(b);
    let (mut q, r) = prod.div_rem(U512::from(denominator));
    if !r.is_zero() {
        q = q.checked_add(U512::from(1u8)).ok_or(SwapMathError::Overflow)?;
    }
    if q > U512::from(U256::MAX) {
        return Err(SwapMathError::Overflow);
    }
    Ok(U256::from_limbs_slice(&q.as_limbs()[..4]))
}

/// Exact `ceil(numerator / denominator)` on `U256`.
#[inline]
pub fn div_rounding_up(numerator: U256, denominator: U256) -> Result<U256, SwapMathError> {
    if denominator.is_zero() {
        return Err(SwapMathError::DivisionByZero);
    }
    let (q, r) = numerator.div_rem(denominator);
    if !r.is_zero() {
        q.checked_add(U256::from(1u8)).ok_or(SwapMathError::Overflow)
    } else {
        Ok(q)
    }
}

/// Exact Uniswap v3/v4 `TickMath.getSqrtPriceAtTick(int24 tick)` in pure integer arithmetic.
pub fn get_sqrt_ratio_at_tick(tick: i32) -> Result<U256, SwapMathError> {
    if !(MIN_TICK..=MAX_TICK).contains(&tick) {
        return Err(SwapMathError::InvalidTick);
    }
    let abs_tick = tick.unsigned_abs();
    let mut ratio: U256 = if (abs_tick & 0x1) != 0 {
        U256::from_str_radix("fffcb933bd6fad37aa2d162d1a594001", 16).unwrap()
    } else {
        U256::from(1u8) << 128
    };

    const FACTORS: [(u32, &str); 19] = [
        (0x2, "fff97272373d413259a46990580e213a"),
        (0x4, "fff2e50f5f656932ef12357cf3c7fdcc"),
        (0x8, "ffe5caca7e10e4e61c3624eaa0941cd0"),
        (0x10, "ffcb9843d60f6159c9db58835c926644"),
        (0x20, "ff973b41fa98c081472e6896dfb254c0"),
        (0x40, "ff2ea16466c96a3843ec78b326b52861"),
        (0x80, "fe5dee046a99a2a811c461f1969c3053"),
        (0x100, "fcbe86c7900a88aedcffc83b479aa3a4"),
        (0x200, "f987a7253ac413176f2b074cf7815e54"),
        (0x400, "f3392b0822b70005940c7a398e4b70f3"),
        (0x800, "e7159475a2c29b7443b29c7fa6e889d9"),
        (0x1000, "d097f3bdfd2022b8845ad8f792aa5825"),
        (0x2000, "a9f746462d870fdf8a65dc1f90e061e5"),
        (0x4000, "70d869a156d2a1b890bb3df62baf32f7"),
        (0x8000, "31be135f97d08fd981231505542fcfa6"),
        (0x10000, "9aa508b5b7a84e1c677de54f3e99bc9"),
        (0x20000, "5d6af8dedb81196699c329225ee604"),
        (0x40000, "2216e584f5fa1ea926041bedfe98"),
        (0x80000, "48a170391f7dc42444e8fa2"),
    ];

    for (bit, hex_val) in FACTORS {
        if (abs_tick & bit) != 0 {
            let f = U256::from_str_radix(hex_val, 16).unwrap();
            ratio = (ratio * f) >> 128;
        }
    }

    if tick > 0 {
        ratio = U256::MAX / ratio;
    }

    let rem: U256 = ratio % (U256::from(1u8) << 32);
    let mut sqrt_price: U256 = ratio >> 32;
    if !rem.is_zero() {
        sqrt_price += U256::from(1u8);
    }
    Ok(sqrt_price)
}

/// Exact `SqrtPriceMath.getAmount0Delta` (`L * (sqrtB - sqrtA) / (sqrtA * sqrtB)` in Q96).
pub fn get_amount_0_delta(
    sqrt_ratio_a_x96: U256,
    sqrt_ratio_b_x96: U256,
    liquidity: u128,
    round_up: bool,
) -> Result<U256, SwapMathError> {
    let (a, b) = if sqrt_ratio_a_x96 > sqrt_ratio_b_x96 {
        (sqrt_ratio_b_x96, sqrt_ratio_a_x96)
    } else {
        (sqrt_ratio_a_x96, sqrt_ratio_b_x96)
    };
    if a.is_zero() {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    let numerator1 = U256::from(liquidity) << 96;
    let numerator2 = b - a;
    if round_up {
        let inner = mul_div_rounding_up(numerator1, numerator2, b)?;
        div_rounding_up(inner, a)
    } else {
        let inner = mul_div(numerator1, numerator2, b)?;
        Ok(inner / a)
    }
}

/// Exact `SqrtPriceMath.getAmount1Delta` (`L * (sqrtB - sqrtA) / Q96`).
pub fn get_amount_1_delta(
    sqrt_ratio_a_x96: U256,
    sqrt_ratio_b_x96: U256,
    liquidity: u128,
    round_up: bool,
) -> Result<U256, SwapMathError> {
    let (a, b) = if sqrt_ratio_a_x96 > sqrt_ratio_b_x96 {
        (sqrt_ratio_b_x96, sqrt_ratio_a_x96)
    } else {
        (sqrt_ratio_a_x96, sqrt_ratio_b_x96)
    };
    if round_up {
        mul_div_rounding_up(U256::from(liquidity), b - a, q96())
    } else {
        mul_div(U256::from(liquidity), b - a, q96())
    }
}

pub fn get_next_sqrt_price_from_amount_0_rounding_up(
    sqrt_p_x96: U256,
    liquidity: u128,
    amount: U256,
    add: bool,
) -> Result<U256, SwapMathError> {
    if amount.is_zero() {
        return Ok(sqrt_p_x96);
    }
    if sqrt_p_x96.is_zero() {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    let numerator1: U256 = U256::from(liquidity) << 96;
    if add {
        if let Some(product) = amount.checked_mul(sqrt_p_x96) {
            if let Some(denominator) = numerator1.checked_add(product) {
                if denominator >= numerator1 {
                    return mul_div_rounding_up(numerator1, sqrt_p_x96, denominator);
                }
            }
        }
        let denom_fallback = (numerator1 / sqrt_p_x96)
            .checked_add(amount)
            .ok_or(SwapMathError::Overflow)?;
        div_rounding_up(numerator1, denom_fallback)
    } else {
        let product = amount
            .checked_mul(sqrt_p_x96)
            .ok_or(SwapMathError::InsufficientLiquidity)?;
        if numerator1 <= product {
            return Err(SwapMathError::InsufficientLiquidity);
        }
        let denominator = numerator1 - product;
        mul_div_rounding_up(numerator1, sqrt_p_x96, denominator)
    }
}

pub fn get_next_sqrt_price_from_amount_1_rounding_down(
    sqrt_p_x96: U256,
    liquidity: u128,
    amount: U256,
    add: bool,
) -> Result<U256, SwapMathError> {
    if liquidity == 0 {
        return if amount.is_zero() {
            Ok(sqrt_p_x96)
        } else {
            Err(SwapMathError::ZeroLiquidity)
        };
    }
    let liq = U256::from(liquidity);
    if add {
        let quotient = if amount <= max_u160() {
            (amount << 96) / liq
        } else {
            mul_div(amount, q96(), liq)?
        };
        sqrt_p_x96
            .checked_add(quotient)
            .ok_or(SwapMathError::Overflow)
    } else {
        let quotient = if amount <= max_u160() {
            div_rounding_up(amount << 96, liq)?
        } else {
            mul_div_rounding_up(amount, q96(), liq)?
        };
        if sqrt_p_x96 <= quotient {
            return Err(SwapMathError::InsufficientLiquidity);
        }
        Ok(sqrt_p_x96 - quotient)
    }
}

/// Exact `SqrtPriceMath.getNextSqrtPriceFromInput`.
pub fn get_next_sqrt_price_from_input(
    sqrt_p_x96: U256,
    liquidity: u128,
    amount_in: U256,
    zero_for_one: bool,
) -> Result<U256, SwapMathError> {
    if sqrt_p_x96.is_zero() {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    if liquidity == 0 {
        return Err(SwapMathError::ZeroLiquidity);
    }
    if zero_for_one {
        get_next_sqrt_price_from_amount_0_rounding_up(sqrt_p_x96, liquidity, amount_in, true)
    } else {
        get_next_sqrt_price_from_amount_1_rounding_down(sqrt_p_x96, liquidity, amount_in, true)
    }
}

/// Exact `SqrtPriceMath.getNextSqrtPriceFromOutput`.
pub fn get_next_sqrt_price_from_output(
    sqrt_p_x96: U256,
    liquidity: u128,
    amount_out: U256,
    zero_for_one: bool,
) -> Result<U256, SwapMathError> {
    if sqrt_p_x96.is_zero() {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    if liquidity == 0 {
        return Err(SwapMathError::ZeroLiquidity);
    }
    if zero_for_one {
        get_next_sqrt_price_from_amount_1_rounding_down(sqrt_p_x96, liquidity, amount_out, false)
    } else {
        get_next_sqrt_price_from_amount_0_rounding_up(sqrt_p_x96, liquidity, amount_out, false)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SwapStepResult {
    pub sqrt_ratio_next_x96: U256,
    pub amount_in: U256,
    pub amount_out: U256,
    pub fee_amount: U256,
}

/// Exact integer Q64.96 Uniswap v3/v4 `SwapMath.computeSwapStep`:
/// - `exact_in == true`: `amount_remaining_abs` is max input tokens (Uniswap v4 `amountRemaining < 0`).
/// - `exact_in == false`: `amount_remaining_abs` is desired output tokens (Uniswap v4 `amountRemaining > 0`).
/// - `zero_for_one` is strictly inferred from `sqrt_ratio_current_x96 >= sqrt_ratio_target_x96`.
pub fn compute_swap_step(
    sqrt_ratio_current_x96: U256,
    sqrt_ratio_target_x96: U256,
    liquidity: u128,
    amount_remaining_abs: U256,
    exact_in: bool,
    fee_pips: u32,
) -> Result<SwapStepResult, SwapMathError> {
    if fee_pips > MAX_FEE_PIPS {
        return Err(SwapMathError::InvalidFeePips);
    }
    if sqrt_ratio_current_x96.is_zero() || sqrt_ratio_target_x96.is_zero() {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    if sqrt_ratio_current_x96 == sqrt_ratio_target_x96 || amount_remaining_abs.is_zero() {
        return Ok(SwapStepResult {
            sqrt_ratio_next_x96: sqrt_ratio_current_x96,
            amount_in: U256::ZERO,
            amount_out: U256::ZERO,
            fee_amount: U256::ZERO,
        });
    }

    let zero_for_one = sqrt_ratio_current_x96 >= sqrt_ratio_target_x96;
    let fee_complement = U256::from(MAX_FEE_PIPS - fee_pips);

    if fee_pips == MAX_FEE_PIPS {
        if !exact_in {
            return Err(SwapMathError::InvalidFeePips);
        }
        return Ok(SwapStepResult {
            sqrt_ratio_next_x96: sqrt_ratio_current_x96,
            amount_in: U256::ZERO,
            amount_out: U256::ZERO,
            fee_amount: amount_remaining_abs,
        });
    }

    let sqrt_ratio_next_x96: U256;
    let mut amount_in: U256;
    let mut amount_out: U256;

    if exact_in {
        let amount_remaining_less_fee =
            mul_div(amount_remaining_abs, fee_complement, U256::from(MAX_FEE_PIPS))?;
        amount_in = if zero_for_one {
            get_amount_0_delta(sqrt_ratio_target_x96, sqrt_ratio_current_x96, liquidity, true)?
        } else {
            get_amount_1_delta(sqrt_ratio_current_x96, sqrt_ratio_target_x96, liquidity, true)?
        };
        if amount_remaining_less_fee >= amount_in {
            sqrt_ratio_next_x96 = sqrt_ratio_target_x96;
        } else {
            sqrt_ratio_next_x96 = get_next_sqrt_price_from_input(
                sqrt_ratio_current_x96,
                liquidity,
                amount_remaining_less_fee,
                zero_for_one,
            )?;
        }

        let max_reached = sqrt_ratio_target_x96 == sqrt_ratio_next_x96;
        if zero_for_one {
            if !max_reached {
                amount_in =
                    get_amount_0_delta(sqrt_ratio_next_x96, sqrt_ratio_current_x96, liquidity, true)?;
            }
            amount_out =
                get_amount_1_delta(sqrt_ratio_next_x96, sqrt_ratio_current_x96, liquidity, false)?;
        } else {
            if !max_reached {
                amount_in =
                    get_amount_1_delta(sqrt_ratio_current_x96, sqrt_ratio_next_x96, liquidity, true)?;
            }
            amount_out =
                get_amount_0_delta(sqrt_ratio_current_x96, sqrt_ratio_next_x96, liquidity, false)?;
        }

        let fee_amount = if !max_reached {
            amount_remaining_abs.saturating_sub(amount_in)
        } else {
            mul_div_rounding_up(amount_in, U256::from(fee_pips), fee_complement)?
        };

        Ok(SwapStepResult {
            sqrt_ratio_next_x96,
            amount_in,
            amount_out,
            fee_amount,
        })
    } else {
        amount_out = if zero_for_one {
            get_amount_1_delta(sqrt_ratio_target_x96, sqrt_ratio_current_x96, liquidity, false)?
        } else {
            get_amount_0_delta(sqrt_ratio_current_x96, sqrt_ratio_target_x96, liquidity, false)?
        };
        if amount_remaining_abs >= amount_out {
            sqrt_ratio_next_x96 = sqrt_ratio_target_x96;
        } else {
            sqrt_ratio_next_x96 = get_next_sqrt_price_from_output(
                sqrt_ratio_current_x96,
                liquidity,
                amount_remaining_abs,
                zero_for_one,
            )?;
        }

        let max_reached = sqrt_ratio_target_x96 == sqrt_ratio_next_x96;
        if zero_for_one {
            amount_in =
                get_amount_0_delta(sqrt_ratio_next_x96, sqrt_ratio_current_x96, liquidity, true)?;
            if !max_reached {
                amount_out = get_amount_1_delta(
                    sqrt_ratio_next_x96,
                    sqrt_ratio_current_x96,
                    liquidity,
                    false,
                )?;
            }
        } else {
            amount_in =
                get_amount_1_delta(sqrt_ratio_current_x96, sqrt_ratio_next_x96, liquidity, true)?;
            if !max_reached {
                amount_out = get_amount_0_delta(
                    sqrt_ratio_current_x96,
                    sqrt_ratio_next_x96,
                    liquidity,
                    false,
                )?;
            }
        }

        if amount_out > amount_remaining_abs {
            amount_out = amount_remaining_abs;
        }

        let fee_amount = mul_div_rounding_up(amount_in, U256::from(fee_pips), fee_complement)?;

        Ok(SwapStepResult {
            sqrt_ratio_next_x96,
            amount_in,
            amount_out,
            fee_amount,
        })
    }
}

// ---------------------------------------------------------------------------
// Lifted Base & Launch Hook Fee Math (`weird-alpha` AI-Symbolic Hook Lifter)
// ---------------------------------------------------------------------------

#[inline(always)]
pub fn eval_eth_launch_hook_fee_ppm(
    block_timestamp: u64,
    opened_at: u64,
    base_fee_ppm: u32,
) -> u32 {
    const LAUNCH_FEE: u64 = 990_000;
    const ANTI_SNIPE_DURATION: u64 = 20;
    let elapsed = block_timestamp.saturating_sub(opened_at);
    if elapsed >= ANTI_SNIPE_DURATION {
        return base_fee_ppm;
    }
    let base = base_fee_ppm as u64;
    (LAUNCH_FEE - ((LAUNCH_FEE - base) * elapsed) / ANTI_SNIPE_DURATION) as u32
}

#[inline(always)]
pub fn eval_eth_launch_hook_net_swap(
    amount_in: u128,
    input_is_quote: bool,
    block_timestamp: u64,
    opened_at: u64,
    base_fee_ppm: u32,
    amm_out_fn: impl FnOnce(u128) -> u128,
) -> u128 {
    const FEE_DENOM: u128 = 1_000_000;
    let rate = eval_eth_launch_hook_fee_ppm(block_timestamp, opened_at, base_fee_ppm) as u128;
    if input_is_quote {
        let fee = (amount_in * rate) / FEE_DENOM;
        amm_out_fn(amount_in.saturating_sub(fee))
    } else {
        let gross_out = amm_out_fn(amount_in);
        let fee = (gross_out * rate) / FEE_DENOM;
        gross_out.saturating_sub(fee)
    }
}

#[inline(always)]
pub fn eval_base_zora_v4_fee_ppm(
    block_timestamp: u64,
    creation_ts: u64,
    is_trend: bool,
) -> u32 {
    const LAUNCH_START: u64 = 990_000;
    const LP_FEE: u64 = 10_000;
    const TREND_FEE: u32 = 100;
    const DURATION: u64 = 10;
    let elapsed = block_timestamp.saturating_sub(creation_ts);
    if elapsed >= DURATION {
        return if is_trend { TREND_FEE } else { LP_FEE as u32 };
    }
    (LAUNCH_START - (elapsed * (LAUNCH_START - LP_FEE)) / DURATION) as u32
}

// ---------------------------------------------------------------------------
// Exact Integer Multi-Hop Cyclic Arbitrage Solver + `mizan_engine2_bnb` Bridge
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct PoolQuoteState {
    pub label: String,
    pub dex: String,
    pub address: String,
    pub token0: String,
    pub token1: String,
    pub dec0: u8,
    pub dec1: u8,
    pub sqrt_price_x96: U256,
    pub tick: i32,
    pub tick_spacing: i32,
    pub liquidity: u128,
    pub fee_pips: u32,
    pub is_v4: bool,
    pub hooks: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CycleLeg {
    pub pool_idx: usize,
    pub zero_for_one: bool,
}

#[derive(Clone, Debug)]
pub struct CycleEvaluation {
    pub amount_in: U256,
    pub amount_out: U256,
    pub gross_profit: U256,
    pub steps: Vec<SwapStepResult>,
}

/// Conservative single-tick-band target price limit (`±tick_span` ticks from current tick)
/// so single-slot0 quotes never extrapolate across unindexed liquidity cliffs.
pub fn conservative_sqrt_limit(
    pool: &PoolQuoteState,
    zero_for_one: bool,
    tick_span: i32,
) -> U256 {
    let span = tick_span.max(pool.tick_spacing.max(1));
    let target_tick = if zero_for_one {
        (pool.tick - span).clamp(MIN_TICK, MAX_TICK)
    } else {
        (pool.tick + span).clamp(MIN_TICK, MAX_TICK)
    };
    let candidate = get_sqrt_ratio_at_tick(target_tick).unwrap_or_else(|_| {
        if zero_for_one {
            min_sqrt_price_plus_1()
        } else {
            max_sqrt_price_minus_1()
        }
    });
    if zero_for_one {
        candidate.min(pool.sqrt_price_x96).max(min_sqrt_price_plus_1())
    } else {
        candidate.max(pool.sqrt_price_x96).min(max_sqrt_price_minus_1())
    }
}

/// Quote a single pool exact-in swap using exact integer `compute_swap_step`.
pub fn quote_pool_exact_in(
    pool: &PoolQuoteState,
    zero_for_one: bool,
    amount_in: U256,
    sqrt_limit_opt: Option<U256>,
) -> Result<SwapStepResult, SwapMathError> {
    if pool.liquidity == 0 {
        return Err(SwapMathError::ZeroLiquidity);
    }
    let sqrt_target = sqrt_limit_opt.unwrap_or_else(|| {
        if zero_for_one {
            min_sqrt_price_plus_1()
        } else {
            max_sqrt_price_minus_1()
        }
    });
    if zero_for_one && sqrt_target > pool.sqrt_price_x96 {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    if !zero_for_one && sqrt_target < pool.sqrt_price_x96 {
        return Err(SwapMathError::InvalidSqrtPrice);
    }
    compute_swap_step(
        pool.sqrt_price_x96,
        sqrt_target,
        pool.liquidity,
        amount_in,
        true,
        pool.fee_pips,
    )
}

/// Quote a single pool exact-out swap using exact integer `compute_swap_step`.
pub fn quote_pool_exact_out(
    pool: &PoolQuoteState,
    zero_for_one: bool,
    amount_out: U256,
    sqrt_limit_opt: Option<U256>,
) -> Result<SwapStepResult, SwapMathError> {
    if pool.liquidity == 0 {
        return Err(SwapMathError::ZeroLiquidity);
    }
    let sqrt_target = sqrt_limit_opt.unwrap_or_else(|| {
        if zero_for_one {
            min_sqrt_price_plus_1()
        } else {
            max_sqrt_price_minus_1()
        }
    });
    compute_swap_step(
        pool.sqrt_price_x96,
        sqrt_target,
        pool.liquidity,
        amount_out,
        false,
        pool.fee_pips,
    )
}

/// Evaluate a 2-hop or 3-hop (or N-hop) cycle exact-in using integer `compute_swap_step` on every leg.
/// Enforces token-continuity (`out_token[i] == in_token[i+1]`) and closed cycle (`out_token[last] == in_token[0]`).
pub fn evaluate_cycle_exact_in(
    pools: &[PoolQuoteState],
    legs: &[CycleLeg],
    amount_in: U256,
    tick_span_cap: Option<i32>,
) -> Result<CycleEvaluation, SwapMathError> {
    if legs.len() < 2 {
        return Err(SwapMathError::InvalidCycle("need at least 2 legs"));
    }
    for (idx, leg) in legs.iter().enumerate() {
        let p = pools
            .get(leg.pool_idx)
            .ok_or(SwapMathError::InvalidCycle("pool index out of bounds"))?;
        let next_leg = &legs[(idx + 1) % legs.len()];
        let next_p = pools
            .get(next_leg.pool_idx)
            .ok_or(SwapMathError::InvalidCycle("next pool index out of bounds"))?;
        let out_tok = if leg.zero_for_one { &p.token1 } else { &p.token0 };
        let next_in = if next_leg.zero_for_one {
            &next_p.token0
        } else {
            &next_p.token1
        };
        if !out_tok.eq_ignore_ascii_case(next_in) {
            return Err(SwapMathError::InvalidCycle("token continuity mismatch"));
        }
    }

    let mut cur_amount = amount_in;
    let mut steps = Vec::with_capacity(legs.len());
    for leg in legs {
        let p = &pools[leg.pool_idx];
        let lim = tick_span_cap.map(|span| conservative_sqrt_limit(p, leg.zero_for_one, span));
        let res = quote_pool_exact_in(p, leg.zero_for_one, cur_amount, lim)?;
        // If swap hit a single-tick cap and left unconsumed input, stop cleanly (do not over-credit output).
        if res.amount_in + res.fee_amount < cur_amount {
            return Ok(CycleEvaluation {
                amount_in,
                amount_out: U256::ZERO,
                gross_profit: U256::ZERO,
                steps,
            });
        }
        cur_amount = res.amount_out;
        steps.push(res);
        if cur_amount.is_zero() {
            break;
        }
    }

    let gross_profit = cur_amount.saturating_sub(amount_in);
    Ok(CycleEvaluation {
        amount_in,
        amount_out: cur_amount,
        gross_profit,
        steps,
    })
}

/// Optimize input size `x in [min_in, max_in]` for a closed cycle via discrete ternary search
/// over exact integer `compute_swap_step` evaluations (strictly concave single-band objective).
pub fn optimize_cycle_exact_in(
    pools: &[PoolQuoteState],
    legs: &[CycleLeg],
    min_in: U256,
    max_in: U256,
    tick_span_cap: Option<i32>,
) -> Result<CycleEvaluation, SwapMathError> {
    if min_in.is_zero() || max_in <= min_in {
        return evaluate_cycle_exact_in(pools, legs, min_in, tick_span_cap);
    }

    let mut lo = min_in;
    let mut hi = max_in;
    let mut best = evaluate_cycle_exact_in(pools, legs, lo, tick_span_cap)?;

    for _ in 0..48 {
        if hi <= lo + U256::from(3u8) {
            break;
        }
        let third = (hi - lo) / U256::from(3u8);
        let m1 = lo + third;
        let m2 = hi - third;
        let e1 = evaluate_cycle_exact_in(pools, legs, m1, tick_span_cap)?;
        let e2 = evaluate_cycle_exact_in(pools, legs, m2, tick_span_cap)?;
        if e1.gross_profit > best.gross_profit {
            best = e1.clone();
        }
        if e2.gross_profit > best.gross_profit {
            best = e2.clone();
        }
        if e1.gross_profit < e2.gross_profit {
            lo = m1;
        } else {
            hi = m2;
        }
    }

    // Fine scan around the narrowed interval [lo, hi]
    let span = hi - lo;
    let step = (span / U256::from(8u8)).max(U256::from(1u8));
    let mut x = lo;
    for _ in 0..=8 {
        if x > hi {
            break;
        }
        let ev = evaluate_cycle_exact_in(pools, legs, x, tick_span_cap)?;
        if ev.gross_profit > best.gross_profit {
            best = ev;
        }
        x = x.saturating_add(step);
    }

    Ok(best)
}

/// Convert `sqrtPriceX96` (Q64.96) + token decimals into `token1_per_token0` human ratio (for BnB screening).
pub fn sqrt_price_x96_to_price_t1_per_t0(sqrt_price_x96: U256, dec0: u8, dec1: u8) -> f64 {
    let sp_u128: u128 = u128::try_from(sqrt_price_x96).unwrap_or(0);
    if sp_u128 == 0 {
        return 0.0;
    }
    let sp = (sp_u128 as f64) / ((1u128 << 96) as f64);
    let raw = sp * sp;
    let dec_scale = 10f64.powi((dec0 as i32) - (dec1 as i32));
    raw * dec_scale
}

/// Solve a multi-venue non-convex arbitrage opportunity via `mizan_engine2_bnb::solve_hook_mode_bnb`.
pub fn solve_multi_venue_with_bnb(
    pools: &[PoolSpec],
    back_rate: f64,
    back_depth: f64,
    base_tx_gas_usd: f64,
) -> (f64, [f64; MAX_POOLS]) {
    let zero_pool = PoolSpec {
        kind: 0,
        base_rate: 0.0,
        depth_l: 0.0,
        fee_low: 0.0,
        fee_high: 0.0,
        x_max: 0.0,
        gas_usd: 0.0,
        kinks: [0.0; 2],
        extra: [0.0; 6],
    };
    let mut arr = [zero_pool; MAX_POOLS];
    let n = pools.len().min(MAX_POOLS);
    arr[..n].copy_from_slice(&pools[..n]);
    let shock = ShockInput {
        n_pools: n,
        back_rate,
        back_depth,
        base_tx_gas_usd,
        pools: arr,
    };
    let mut alloc = [0.0f64; MAX_POOLS];
    let gross = solve_hook_mode_bnb(&shock, &mut alloc, 256);
    (gross, alloc)
}
