use k256::ecdsa::SigningKey;
use mizan_base_arb::feed::{
    build_mc3_payload, decode_mc3_response, verified_base_pools, BaseFeedStream, FeedMode,
    DEFAULT_BASE_RPC_URL, DEFAULT_BASE_WS_URL,
};
use mizan_base_arb::halal::{
    is_halal_cycle, is_halal_lp_token, is_halal_token, is_hard_forbidden_token, parse_eth_address,
    token_decimals, BASE_ADDR_AAVE, BASE_ADDR_AERO, BASE_ADDR_CBBTC, BASE_ADDR_CBETH,
    BASE_ADDR_EURC, BASE_ADDR_MORPHO, BASE_ADDR_NATIVE_ETH, BASE_ADDR_NOICE, BASE_ADDR_PAXG,
    BASE_ADDR_TAO, BASE_ADDR_UNI, BASE_ADDR_USDC, BASE_ADDR_VVV, BASE_ADDR_WETH, BASE_ADDR_WSTETH,
};
use mizan_base_arb::sequencer::{
    build_signed_eip1559_tx, encode_execute_v4_unlock_atomic_cycle, evaluate_tick_shadow,
    fn_selector, PoolKeyParam, SequencerClient, V3SwapStepParam, V4UnlockCycleParam,
    BASE_CHAIN_ID, DEFAULT_BASE_SEQUENCER_RPC,
};
use mizan_base_arb::swap_math::{
    compute_swap_step, eval_base_zora_v4_fee_ppm, eval_eth_launch_hook_fee_ppm,
    eval_eth_launch_hook_net_swap, evaluate_cycle_exact_in, get_sqrt_ratio_at_tick,
    max_sqrt_price_x96, min_sqrt_price_x96, mul_div, mul_div_rounding_up, optimize_cycle_exact_in,
    q96, solve_multi_venue_with_bnb, CycleLeg, PoolQuoteState, MAX_TICK, MIN_TICK,
};
use mizan_engine2_bnb::PoolSpec;
use ruint::aliases::U256;

#[test]
fn halal_whitelist_and_hard_exclusions() {
    let approved = [
        BASE_ADDR_NATIVE_ETH,
        BASE_ADDR_WETH,
        BASE_ADDR_USDC,
        BASE_ADDR_EURC,
        BASE_ADDR_PAXG,
        BASE_ADDR_TAO,
        BASE_ADDR_AERO,
        BASE_ADDR_UNI,
        BASE_ADDR_NOICE,
        BASE_ADDR_CBBTC,
    ];
    for addr in approved {
        assert!(is_halal_token(addr), "expected halal: {addr}");
        assert!(is_halal_lp_token(addr), "expected halal LP: {addr}");
        assert!(!is_hard_forbidden_token(addr));
    }

    assert_eq!(token_decimals("TAO"), Some(18));
    assert_eq!(token_decimals("USDC"), Some(6));
    assert_eq!(token_decimals("cbBTC"), Some(8));
    assert!(is_halal_token("noice"));
    assert!(is_halal_token("NATIVE_ETH"));

    // Hard-forbidden riba / LST / excluded LP assets (by address & symbol)
    let forbidden = [
        BASE_ADDR_AAVE,
        BASE_ADDR_MORPHO,
        BASE_ADDR_CBETH,
        BASE_ADDR_WSTETH,
        BASE_ADDR_VVV,
        "AAVE",
        "MORPHO",
        "cbETH",
        "wstETH",
        "VVV",
        "rETH",
        "stETH",
        "sUSDS",
        "sUSDe",
        "USDY",
        "PENDLE",
        "GMX",
        "SNX",
        "DYDX",
        "HYPE",
        "SPY",
        "0x1234567890123456789012345678901234567890",
    ];
    for tok in forbidden {
        assert!(!is_halal_token(tok), "must reject non-halal token: {tok}");
        assert!(!is_halal_lp_token(tok), "must reject non-halal LP: {tok}");
    }
    assert!(is_hard_forbidden_token(BASE_ADDR_VVV));
    assert!(is_hard_forbidden_token(BASE_ADDR_AAVE));

    assert!(is_halal_cycle(&[BASE_ADDR_WETH, BASE_ADDR_TAO, BASE_ADDR_USDC]).is_ok());
    assert!(is_halal_cycle(&[BASE_ADDR_WETH, BASE_ADDR_AAVE, BASE_ADDR_USDC]).is_err());
    assert!(is_halal_cycle(&[BASE_ADDR_WETH, BASE_ADDR_MORPHO]).is_err());
    assert!(is_halal_cycle(&[BASE_ADDR_USDC, BASE_ADDR_VVV]).is_err());
    assert!(is_halal_cycle(&[]).is_err());
}

#[test]
fn swap_math_512bit_and_tick_math() {
    // 512-bit intermediate product (a * b exceeds U256::MAX!)
    let two_pow_200 = U256::from(1u8) << 200;
    let two_pow_100 = U256::from(1u8) << 100;
    let res = mul_div(two_pow_200, two_pow_200, two_pow_200).unwrap();
    assert_eq!(res, two_pow_200);

    let res_round = mul_div_rounding_up(
        two_pow_200 + U256::from(1u8),
        two_pow_100,
        two_pow_100 + U256::from(1u8),
    )
    .unwrap();
    let res_floor = mul_div(
        two_pow_200 + U256::from(1u8),
        two_pow_100,
        two_pow_100 + U256::from(1u8),
    )
    .unwrap();
    assert_eq!(res_round, res_floor + U256::from(1u8));

    assert_eq!(get_sqrt_ratio_at_tick(0).unwrap(), q96());
    assert_eq!(get_sqrt_ratio_at_tick(MIN_TICK).unwrap(), min_sqrt_price_x96());
    assert_eq!(get_sqrt_ratio_at_tick(MAX_TICK).unwrap(), max_sqrt_price_x96());
}

#[test]
fn compute_swap_step_exact_in_and_out_all_directions() {
    let sp0 = get_sqrt_ratio_at_tick(0).unwrap();
    let sp_lo = get_sqrt_ratio_at_tick(-200).unwrap();
    let sp_hi = get_sqrt_ratio_at_tick(200).unwrap();
    let liq = 10_000_000_000_000_000_000u128; // 1e19
    let fee = 3_000u32; // 30 bps

    // 1) zero_for_one, exact_in (partial fill)
    let amt_in = U256::from(10_000_000_000_000_000u128); // 0.01e18
    let step_01_in = compute_swap_step(sp0, sp_lo, liq, amt_in, true, fee).unwrap();
    assert!(step_01_in.sqrt_ratio_next_x96 < sp0 && step_01_in.sqrt_ratio_next_x96 > sp_lo);
    assert_eq!(step_01_in.amount_in + step_01_in.fee_amount, amt_in);
    assert!(step_01_in.amount_out > U256::ZERO && step_01_in.amount_out < amt_in);

    // 2) zero_for_one, exact_out matching exact output produced above
    let step_01_out =
        compute_swap_step(sp0, sp_lo, liq, step_01_in.amount_out, false, fee).unwrap();
    assert_eq!(step_01_out.amount_out, step_01_in.amount_out);
    assert!(
        step_01_out.amount_in + step_01_out.fee_amount >= amt_in - U256::from(2u8)
            && step_01_out.amount_in + step_01_out.fee_amount <= amt_in + U256::from(2u8)
    );

    // 3) one_for_zero, exact_in (partial fill)
    let step_10_in = compute_swap_step(sp0, sp_hi, liq, amt_in, true, fee).unwrap();
    assert!(step_10_in.sqrt_ratio_next_x96 > sp0 && step_10_in.sqrt_ratio_next_x96 < sp_hi);
    assert_eq!(step_10_in.amount_in + step_10_in.fee_amount, amt_in);
    assert!(step_10_in.amount_out > U256::ZERO);

    // 4) one_for_zero, exact_out reaching target cap
    let huge_out = U256::from(1_000_000_000_000_000_000_000u128);
    let step_10_cap = compute_swap_step(sp0, sp_hi, liq, huge_out, false, fee).unwrap();
    assert_eq!(step_10_cap.sqrt_ratio_next_x96, sp_hi);
    assert!(step_10_cap.amount_out < huge_out);
    assert!(step_10_cap.fee_amount > U256::ZERO);
}

#[test]
fn lifted_base_dynamic_hook_fee_math() {
    assert_eq!(eval_base_zora_v4_fee_ppm(1000, 1000, false), 990_000);
    assert_eq!(eval_base_zora_v4_fee_ppm(1005, 1000, false), 500_000);
    assert_eq!(eval_base_zora_v4_fee_ppm(1010, 1000, false), 10_000);
    assert_eq!(eval_base_zora_v4_fee_ppm(1015, 1000, true), 100);

    assert_eq!(eval_eth_launch_hook_fee_ppm(2000, 2000, 3_000), 990_000);
    assert_eq!(eval_eth_launch_hook_fee_ppm(2020, 2000, 3_000), 3_000);

    let net_q = eval_eth_launch_hook_net_swap(1_000_000, true, 2020, 2000, 3_000, |x| x * 2);
    assert_eq!(net_q, (1_000_000 - 3_000) * 2);
}

#[test]
fn cyclic_2hop_3hop_solver_and_bnb_integration() {
    let sp_weth_usdc_a = get_sqrt_ratio_at_tick(-202_840).unwrap();
    // Pool B is 60 ticks higher (+60 bps in WETH/USDC price -> sell WETH on B, buy WETH on A)
    let sp_weth_usdc_b = get_sqrt_ratio_at_tick(-202_780).unwrap();
    let sp_tao_weth = get_sqrt_ratio_at_tick(-21_000).unwrap();
    let sp_tao_usdc = get_sqrt_ratio_at_tick(-21_000 - (-202_760)).unwrap();

    let pools = vec![
        PoolQuoteState {
            label: "WETH/USDC A".into(),
            dex: "uni_v3".into(),
            address: "0xd0b53d9277642d899df5c87a3966a349a798f224".into(),
            token0: BASE_ADDR_WETH.into(),
            token1: BASE_ADDR_USDC.into(),
            dec0: 18,
            dec1: 6,
            sqrt_price_x96: sp_weth_usdc_a,
            tick: -202_840,
            tick_spacing: 10,
            liquidity: 5_000_000_000_000_000_000u128,
            fee_pips: 500,
            is_v4: false,
            hooks: "0x0000000000000000000000000000000000000000".into(),
        },
        PoolQuoteState {
            label: "WETH/USDC B".into(),
            dex: "aero_cl".into(),
            address: "0xb2cc224c1c9fee385f8ad6a55b4d94e92359dc59".into(),
            token0: BASE_ADDR_WETH.into(),
            token1: BASE_ADDR_USDC.into(),
            dec0: 18,
            dec1: 6,
            sqrt_price_x96: sp_weth_usdc_b,
            tick: -202_780,
            tick_spacing: 100,
            liquidity: 4_000_000_000_000_000_000u128,
            fee_pips: 138,
            is_v4: false,
            hooks: "0x0000000000000000000000000000000000000000".into(),
        },
        PoolQuoteState {
            label: "TAO/WETH".into(),
            dex: "uni_v3".into(),
            address: "0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A".into(),
            token0: BASE_ADDR_WETH.into(),
            token1: BASE_ADDR_TAO.into(),
            dec0: 18,
            dec1: 18,
            sqrt_price_x96: sp_tao_weth,
            tick: -21_000,
            tick_spacing: 60,
            liquidity: 800_000_000_000_000_000_000u128,
            fee_pips: 3000,
            is_v4: false,
            hooks: "0x0000000000000000000000000000000000000000".into(),
        },
        PoolQuoteState {
            label: "TAO/USDC".into(),
            dex: "aero_cl".into(),
            address: "0x0b4bdb67D9E755bD8d15328ef809Edf03C28aDB8".into(),
            token0: BASE_ADDR_USDC.into(),
            token1: BASE_ADDR_TAO.into(),
            dec0: 6,
            dec1: 18,
            sqrt_price_x96: sp_tao_usdc,
            tick: -21_000 + 202_760,
            tick_spacing: 200,
            liquidity: 500_000_000_000_000_000u128,
            fee_pips: 500,
            is_v4: false,
            hooks: "0x0000000000000000000000000000000000000000".into(),
        },
    ];

    // 2-hop profitable cycle: WETH -> USDC (Pool B) -> WETH (Pool A)
    let legs_2hop = [
        CycleLeg {
            pool_idx: 1,
            zero_for_one: true,
        },
        CycleLeg {
            pool_idx: 0,
            zero_for_one: false,
        },
    ];
    let opt_2hop = optimize_cycle_exact_in(
        &pools,
        &legs_2hop,
        U256::from(10_000_000_000_000_000u128),
        U256::from(5_000_000_000_000_000_000u128),
        Some(40),
    )
    .unwrap();
    assert!(
        opt_2hop.gross_profit > U256::ZERO,
        "expected positive 2-hop profit, got {:?}",
        opt_2hop
    );

    // Reverse direction must yield zero profit
    let rev_2hop = evaluate_cycle_exact_in(
        &pools,
        &[
            CycleLeg {
                pool_idx: 0,
                zero_for_one: true,
            },
            CycleLeg {
                pool_idx: 1,
                zero_for_one: false,
            },
        ],
        U256::from(100_000_000_000_000_000u128),
        Some(40),
    )
    .unwrap();
    assert_eq!(rev_2hop.gross_profit, U256::ZERO);

    // 3-hop cycle: WETH -> TAO (pool 2) -> USDC (pool 3) -> WETH (pool 0)
    let legs_3hop = [
        CycleLeg {
            pool_idx: 2,
            zero_for_one: true,
        },
        CycleLeg {
            pool_idx: 3,
            zero_for_one: false,
        },
        CycleLeg {
            pool_idx: 0,
            zero_for_one: false,
        },
    ];
    let opt_3hop = optimize_cycle_exact_in(
        &pools,
        &legs_3hop,
        U256::from(10_000_000_000_000_000u128),
        U256::from(2_000_000_000_000_000_000u128),
        Some(50),
    )
    .unwrap();
    assert!(opt_3hop.steps.len() == 3);

    // mizan_engine2_bnb integration
    let (bnb_gross, alloc) = solve_multi_venue_with_bnb(
        &[PoolSpec {
            kind: 1,
            base_rate: 1.006,
            depth_l: 1_000_000.0,
            fee_low: 0.0005,
            fee_high: 0.0005,
            x_max: 50_000.0,
            gas_usd: 0.01,
            kinks: [50_000.0, 0.0],
            extra: [0.0; 6],
        }],
        0.9995,
        1_000_000.0,
        0.01,
    );
    assert!(bnb_gross > 1.0 && alloc[0] > 0.0, "got bnb_gross={bnb_gross}, alloc={}", alloc[0]);
}

#[test]
fn multicall3_payload_and_aerocl_6word_slot0_decode() {
    let pools = verified_base_pools();
    assert!(pools.len() >= 8);
    let payload = build_mc3_payload(&pools[..2]);
    assert!(payload.starts_with("0x399542e9"));

    // Construct synthetic tryBlockAndAggregate return for 2 pools (6 subcalls):
    // Pool 0: 7-word UniV3 slot0, Pool 1: 6-word AeroCL slot0 with negative tick (-202840)
    let mut words: Vec<[u8; 32]> = Vec::new();
    let push_u64 = |w: &mut Vec<[u8; 32]>, v: u64| {
        let mut arr = [0u8; 32];
        arr[24..32].copy_from_slice(&v.to_be_bytes());
        w.push(arr);
    };
    let push_u256 = |w: &mut Vec<[u8; 32]>, v: U256| {
        w.push(v.to_be_bytes::<32>());
    };
    let push_i32 = |w: &mut Vec<[u8; 32]>, v: i32| {
        let mut arr = [if v < 0 { 0xff } else { 0x00 }; 32];
        arr[28..32].copy_from_slice(&v.to_be_bytes());
        w.push(arr);
    };

    // Header: blockNumber, blockHash, offset to Result[] (=96), array len (=6)
    push_u64(&mut words, 77_364_133);
    words.push([0x11; 32]);
    push_u64(&mut words, 96);
    push_u64(&mut words, 6);

    // 6 offsets relative to elem_table (which starts right after array len).
    // Let's encode each Result struct sequentially after the 6 offset slots.
    let sp0 = get_sqrt_ratio_at_tick(-21_000).unwrap();
    let sp1 = get_sqrt_ratio_at_tick(-202_840).unwrap();

    // Build each subcall bytes
    let make_slot0_7 = |sp: U256, tick: i32| {
        let mut b = Vec::new();
        b.extend_from_slice(&sp.to_be_bytes::<32>());
        let mut t = [if tick < 0 { 0xff } else { 0x00 }; 32];
        t[28..32].copy_from_slice(&tick.to_be_bytes());
        b.extend_from_slice(&t);
        b.extend_from_slice(&[0u8; 5 * 32]);
        b
    };
    let make_slot0_6 = |sp: U256, tick: i32| {
        let mut b = Vec::new();
        b.extend_from_slice(&sp.to_be_bytes::<32>());
        let mut t = [if tick < 0 { 0xff } else { 0x00 }; 32];
        t[28..32].copy_from_slice(&tick.to_be_bytes());
        b.extend_from_slice(&t);
        b.extend_from_slice(&[0u8; 4 * 32]); // 6 words total (AeroCL!)
        b
    };
    let make_u128_word = |v: u128| U256::from(v).to_be_bytes::<32>().to_vec();

    let items_bytes = vec![
        make_slot0_7(sp0, -21_000),
        make_u128_word(650_000_000_000_000_000_000u128),
        make_u128_word(3000),
        make_slot0_6(sp1, -202_840),
        make_u128_word(120_000_000_000_000_000u128),
        make_u128_word(8000),
    ];

    let mut body_bytes: Vec<u8> = Vec::new();
    let mut rel_offsets: Vec<usize> = Vec::new();
    let table_size = 6 * 32;
    for b in &items_bytes {
        rel_offsets.push(table_size + body_bytes.len());
        // Result struct: success=1, offset to bytes=64, len, padded data
        body_bytes.extend_from_slice(&U256::from(1u8).to_be_bytes::<32>());
        body_bytes.extend_from_slice(&U256::from(64u8).to_be_bytes::<32>());
        body_bytes.extend_from_slice(&U256::from(b.len() as u64).to_be_bytes::<32>());
        body_bytes.extend_from_slice(b);
    }

    for off in rel_offsets {
        push_u64(&mut words, off as u64);
    }
    let _ = (push_u256, push_i32); // silence unused helper closure warnings
    let mut raw: Vec<u8> = words.into_iter().flat_map(|w| w.into_iter()).collect();
    raw.extend_from_slice(&body_bytes);

    let (blk, decoded) = decode_mc3_response(&pools[..2], &raw).unwrap();
    assert_eq!(blk, 77_364_133);
    assert_eq!(decoded.len(), 2);
    assert_eq!(decoded[0].sqrt_price_x96, sp0);
    assert_eq!(decoded[0].tick, -21_000);
    assert_eq!(decoded[0].fee_pips, 3000);
    assert_eq!(decoded[1].sqrt_price_x96, sp1);
    assert_eq!(decoded[1].tick, -202_840);
    assert_eq!(decoded[1].fee_pips, 8000);
}

#[test]
fn sequencer_abi_eip1559_and_shadow_mode_safety() {
    let weth = parse_eth_address(BASE_ADDR_WETH).unwrap();
    let usdc = parse_eth_address(BASE_ADDR_USDC).unwrap();
    let aave = parse_eth_address(BASE_ADDR_AAVE).unwrap();

    // Non-halal AAVE must fail ABI encoding
    let bad_param = V4UnlockCycleParam {
        v4_key: PoolKeyParam {
            currency0: weth,
            currency1: aave,
            fee: 3000,
            tick_spacing: 60,
            hooks: [0u8; 20],
        },
        v4_zero_for_one: true,
        v4_amount_specified_neg: true,
        v4_amount_specified_abs: U256::from(1_000_000u64),
        v3_steps: vec![],
        profit_token: weth,
        min_profit: U256::from(1u8),
    };
    assert!(encode_execute_v4_unlock_atomic_cycle(&bad_param).is_err());

    // Valid Halal cycle ABI encoding
    let good_param = V4UnlockCycleParam {
        v4_key: PoolKeyParam {
            currency0: weth,
            currency1: usdc,
            fee: 500,
            tick_spacing: 10,
            hooks: [0u8; 20],
        },
        v4_zero_for_one: true,
        v4_amount_specified_neg: true,
        v4_amount_specified_abs: U256::from(100_000_000_000_000_000u128),
        v3_steps: vec![V3SwapStepParam {
            pool: parse_eth_address("0xb2cc224c1c9fee385f8ad6a55b4d94e92359dc59").unwrap(),
            zero_for_one: false,
            amount_in: U256::ZERO,
        }],
        profit_token: weth,
        min_profit: U256::from(10_000_000_000_000u128),
    };
    let calldata = encode_execute_v4_unlock_atomic_cycle(&good_param).unwrap();
    let expected_sel = fn_selector(
        "executeV4UnlockAtomicCycle(((address,address,uint24,int24,address),bool,int256,(address,bool,uint256)[],address,uint256))",
    );
    assert_eq!(&calldata[0..4], &expected_sel);
    assert_eq!(calldata.len(), 4 + 32 * (1 + 10 + 1 + 3));

    // Build signed Type-2 EIP-1559 tx using a deterministic test-only ephemeral key (never broadcast!)
    let test_sk = SigningKey::from_slice(&[0x42u8; 32]).unwrap();
    let (raw_tx, tx_hash) = build_signed_eip1559_tx(
        &test_sk,
        BASE_CHAIN_ID,
        0,
        1_000_000,
        20_000_000,
        320_000,
        [0x99u8; 20],
        0,
        &calldata,
    )
    .unwrap();
    assert_eq!(raw_tx[0], 0x02);
    assert_ne!(tx_hash, [0u8; 32]);

    // Shadow-mode SequencerClient must hard-block broadcast
    let seq = SequencerClient::new(DEFAULT_BASE_SEQUENCER_RPC.to_string(), false);
    assert!(seq.submit_raw_tx(&raw_tx).is_err());

    // Simulated shadow feed + evaluation must never broadcast
    let mut feed = BaseFeedStream::connect(
        DEFAULT_BASE_WS_URL.to_string(),
        DEFAULT_BASE_RPC_URL.to_string(),
        true,
    );
    assert_eq!(feed.mode, FeedMode::SimulatedFallback);
    for _ in 0..3 {
        let tick = feed.next_tick();
        let rep = evaluate_tick_shadow(&tick);
        assert!(!rep.tx_broadcast);
        assert_eq!(rep.halal_pools_rejected, 0);
        assert_eq!(rep.halal_status, "PASS_100PCT_PURE_SPOT");
        assert!(rep.cycles_evaluated > 0);
    }
}
