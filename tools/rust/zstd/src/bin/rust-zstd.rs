//! rust-zstd 0.4.1 with default features off (no rayon workers): one thread. Encodes with checksums.

#[path = "../common.rs"]
mod common;

use std::io::{self, BufRead, Write};

fn compress(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let options = rust_zstd::CompressOptions { level, checksum: true, ..Default::default() };
    let mut encoder = rust_zstd::Encoder::new(output, options);
    io::copy(input, &mut encoder)?;
    let output = encoder.finish().map_err(common::other)?;
    output.flush()
}

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut reader = rust_zstd::DecompressReader::new(input);
    io::copy(&mut reader, output).map(|_| ())
}

fn compress_records(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let options = rust_zstd::CompressOptions { level, checksum: true, ..Default::default() };
    let mut compressor = rust_zstd::Compressor::new(options);
    common::map_records(input, output, |item, frame| {
        compressor.compress(item, frame);
        Ok(())
    })
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decompressor = rust_zstd::Decompressor::new();
    common::map_records(input, output, |item, plain| {
        decompressor.decompress_into(item, plain).map_err(common::other)
    })
}

fn main() {
    common::run(
        "rust-zstd",
        "0.4.1",
        Some(compress),
        decompress,
        Some(compress_records),
        decompress_records,
    );
}
