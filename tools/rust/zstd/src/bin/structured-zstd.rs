//! structured-zstd 0.4.3 with the scalar, SSE, BMI2, and AVX2 kernels chosen at run time: one thread.

#[path = "../common.rs"]
mod common;

use std::io::{self, BufRead, Write};

fn compress(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let level = structured_zstd::encoding::CompressionLevel::from_level(level);
    let mut encoder = structured_zstd::encoding::StreamingEncoder::new(output, level);
    io::copy(input, &mut encoder)?;
    let output = encoder.finish().map_err(common::other)?;
    output.flush()
}

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut reader = structured_zstd::decoding::StreamingDecoder::new(input);
    io::copy(&mut reader, output).map(|_| ())
}

fn main() {
    common::run("structured-zstd", "0.4.3", Some(compress), decompress);
}
