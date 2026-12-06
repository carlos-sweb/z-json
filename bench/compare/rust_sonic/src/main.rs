use sonic_rs::{JsonContainerTrait, JsonValueTrait, Value};
use std::env;
use std::fs;
use std::hint::black_box;
use std::time::Instant;

const CASE_IDS: [&str; 6] = [
    "twitter_like",
    "canada_like",
    "citm_like",
    "strings_clean",
    "strings_escaped",
    "small_api",
];

fn count_nodes(v: &Value) -> u64 {
    if let Some(arr) = v.as_array() {
        let mut n = 1u64;
        for item in arr.iter() {
            n += count_nodes(item);
        }
        n
    } else if let Some(obj) = v.as_object() {
        let mut n = 1u64;
        for (_, val) in obj.iter() {
            n += count_nodes(val);
        }
        n
    } else {
        1
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let corpus_dir = args
        .get(1)
        .map(|s| s.as_str())
        .unwrap_or("bench/compare/corpus");

    print!("{{\"engine\":\"sonic_rs\",\"version\":\"0.5\",\"cases\":{{");
    for (idx, cid) in CASE_IDS.iter().enumerate() {
        let path = format!("{}/{}.json", corpus_dir, cid);
        let input = fs::read_to_string(&path).expect("read corpus");
        let len = input.len();
        let is_small = len < 4096;
        let parse_iters: usize = if is_small {
            30000
        } else if len < 800_000 {
            40
        } else {
            15
        };
        let str_iters: usize = if is_small {
            30000
        } else if len < 800_000 {
            40
        } else {
            15
        };

        let warm: Value = sonic_rs::from_str(&input).expect("parse");
        let checksum = count_nodes(&warm);
        let warm_str = sonic_rs::to_string(&warm).expect("stringify");
        let str_bytes = warm_str.len();

        let mut parse_samples = [0.0f64; 5];
        for slot in &mut parse_samples {
            let t0 = Instant::now();
            for _ in 0..parse_iters {
                let v: Value = sonic_rs::from_str(black_box(&input)).expect("parse");
                black_box(v);
            }
            *slot = t0.elapsed().as_nanos() as f64 / parse_iters as f64;
        }
        parse_samples.sort_by(|a, b| a.total_cmp(b));
        let parse_ns = parse_samples[2];
        let parse_mbps = (len as f64 / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        let mut str_samples = [0.0f64; 5];
        for slot in &mut str_samples {
            let t0 = Instant::now();
            for _ in 0..str_iters {
                let s = sonic_rs::to_string(black_box(&warm)).expect("stringify");
                black_box(s);
            }
            *slot = t0.elapsed().as_nanos() as f64 / str_iters as f64;
        }
        str_samples.sort_by(|a, b| a.total_cmp(b));
        let str_ns = str_samples[2];
        let str_mbps = (str_bytes as f64 / (1024.0 * 1024.0)) / (str_ns / 1e9);

        if idx != 0 {
            print!(",");
        }
        print!(
            "\"{}\":{{\"bytes\":{},\"parse_mbps\":{:.2},\"parse_ns\":{:.1},\"stringify_mbps\":{:.2},\"stringify_ns\":{:.1},\"stringify_bytes\":{},\"checksum\":{}}}",
            cid, len, parse_mbps, parse_ns, str_mbps, str_ns, str_bytes, checksum
        );
    }
    println!("}}}}");
}
