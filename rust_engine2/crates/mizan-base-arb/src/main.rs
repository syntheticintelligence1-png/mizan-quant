use std::env;
use std::time::Instant;

use mizan_base_arb::feed::{BaseFeedStream, DEFAULT_BASE_RPC_URL, DEFAULT_BASE_WS_URL};
use mizan_base_arb::sequencer::{
    evaluate_tick_shadow, SequencerClient, DEFAULT_BASE_SEQUENCER_RPC,
};
use serde_json::json;

struct CliArgs {
    shadow: bool,
    live: bool,
    max_ticks: u64,
    timeout_sec: u64,
    ws_url: String,
    rpc_url: String,
    fallback_sim: bool,
}

fn parse_args() -> CliArgs {
    let mut shadow = true;
    let mut live = false;
    let mut max_ticks: u64 = 0;
    let mut timeout_sec: u64 = 20;
    let mut ws_url = env::var("BASE_WS_URL").unwrap_or_else(|_| DEFAULT_BASE_WS_URL.to_string());
    let mut rpc_url = env::var("BASE_RPC_URL").unwrap_or_else(|_| DEFAULT_BASE_RPC_URL.to_string());
    let mut fallback_sim = false;

    let args: Vec<String> = env::args().collect();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--shadow" => {
                shadow = true;
                live = false;
                i += 1;
            }
            "--live" => {
                live = true;
                shadow = false;
                i += 1;
            }
            "--max-ticks" if i + 1 < args.len() => {
                max_ticks = args[i + 1].parse().unwrap_or(0);
                i += 2;
            }
            "--timeout-sec" if i + 1 < args.len() => {
                timeout_sec = args[i + 1].parse().unwrap_or(20);
                i += 2;
            }
            "--ws-url" if i + 1 < args.len() => {
                ws_url = args[i + 1].clone();
                i += 2;
            }
            "--rpc-url" if i + 1 < args.len() => {
                rpc_url = args[i + 1].clone();
                i += 2;
            }
            "--fallback-sim" => {
                fallback_sim = true;
                i += 1;
            }
            _ => i += 1,
        }
    }

    CliArgs {
        shadow,
        live,
        max_ticks,
        timeout_sec,
        ws_url,
        rpc_url,
        fallback_sim,
    }
}

fn main() {
    let cfg = parse_args();
    if cfg.live {
        if env::var("BASE_ARB_SIGNER_KEY").is_err() || env::var("MIZAN_BASE_EXECUTOR").is_err() {
            eprintln!(
                "Refusing --live execution without BASE_ARB_SIGNER_KEY and MIZAN_BASE_EXECUTOR env vars; exiting safely with zero broadcasts."
            );
            std::process::exit(2);
        }
    }

    let sequencer_rpc =
        env::var("BASE_SEQUENCER_RPC").unwrap_or_else(|_| DEFAULT_BASE_SEQUENCER_RPC.to_string());
    // Hard safety guard: never allow broadcasts in shadow mode.
    let _seq_client = SequencerClient::new(sequencer_rpc.clone(), cfg.live && !cfg.shadow);

    let mut feed = BaseFeedStream::connect(cfg.ws_url.clone(), cfg.rpc_url.clone(), cfg.fallback_sim);
    println!(
        "=== MIZAN Engine #3 (mizan-base-arb) | chainId=8453 | mode={} | feed={} ===",
        if cfg.shadow { "SHADOW (ZERO BROADCASTS)" } else { "LIVE" },
        feed.mode.as_str()
    );
    println!(
        "  ws_url={} | rpc_url={} | seq_rpc={} | anchor_pools={}",
        cfg.ws_url,
        cfg.rpc_url,
        sequencer_rpc,
        feed.descriptors.len()
    );

    let t_start = Instant::now();
    let mut ticks_done: u64 = 0;
    let mut total_cycles: usize = 0;
    let mut positive_net_opps: u64 = 0;
    let mut cum_gross_usd: f64 = 0.0;
    let mut cum_net_surplus_usd: f64 = 0.0;
    let mut max_solve_us: f64 = 0.0;

    loop {
        if cfg.max_ticks > 0 && ticks_done >= cfg.max_ticks {
            break;
        }
        if cfg.timeout_sec > 0 && t_start.elapsed().as_secs() >= cfg.timeout_sec {
            break;
        }

        let tick = feed.next_tick();
        let rep = evaluate_tick_shadow(&tick);
        ticks_done += 1;
        total_cycles += rep.cycles_evaluated;
        if rep.solve_latency_us > max_solve_us {
            max_solve_us = rep.solve_latency_us;
        }
        if rep.net_surplus_usd > 0.0 {
            positive_net_opps += 1;
            cum_gross_usd += rep.best_gross_usd;
            cum_net_surplus_usd += rep.net_surplus_usd;
        }

        println!(
            "[tick={:3} | blk={}] feed={} ws_head={} baseFee={:.5}gwei pools={}/{} cycles={} solve={:.1}us | bnb=${:.4} gross=${:.4} gas=${:.5} net=${:+.4} halal={} tx_broadcast={} route={}",
            rep.tick_idx,
            rep.block_number,
            rep.feed_mode,
            rep.ws_head_received,
            rep.base_fee_gwei,
            rep.halal_pools_passed,
            rep.pools_live,
            rep.cycles_evaluated,
            rep.solve_latency_us,
            rep.bnb_gross_usd,
            rep.best_gross_usd,
            rep.gas_cost_usd,
            rep.net_surplus_usd,
            rep.halal_status,
            rep.tx_broadcast,
            rep.best_cycle_desc,
        );
    }

    let summary = json!({
        "engine": "mizan-base-arb",
        "chain_id": 8453,
        "shadow_mode": cfg.shadow,
        "tx_broadcast_count": 0,
        "elapsed_sec": (t_start.elapsed().as_secs_f64() * 100.0).round() / 100.0,
        "ticks_completed": ticks_done,
        "final_feed_mode": feed.mode.as_str(),
        "total_cycles_evaluated": total_cycles,
        "positive_net_opportunities": positive_net_opps,
        "cum_gross_usd": (cum_gross_usd * 10000.0).round() / 10000.0,
        "cum_net_surplus_usd": (cum_net_surplus_usd * 10000.0).round() / 10000.0,
        "max_solve_latency_us": (max_solve_us * 10.0).round() / 10.0,
    });
    println!("\n=== MIZAN-BASE-ARB SHADOW SUMMARY ===");
    println!("{}", serde_json::to_string_pretty(&summary).unwrap());
}
