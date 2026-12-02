//! structured-zstd 0.4.3 with the scalar, SSE, BMI2, and AVX2 kernels chosen at run time: one thread.

#[path = "../common.rs"]
mod common;

use std::io::{self, BufRead, Read, Write};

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

fn compress_records(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let level = structured_zstd::encoding::CompressionLevel::from_level(level);
    let mut context = structured_zstd::encoding::CompressionContext::new(level);
    common::map_records(input, output, |item, frame| {
        let mut encoder = structured_zstd::encoding::StreamingEncoder::with_context(Vec::new(), &mut context);
        encoder.write_all(item)?;
        *frame = encoder.finish().map_err(common::other)?;
        Ok(())
    })
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = structured_zstd::decoding::FrameDecoder::new();
    common::map_records(input, output, |item, plain| {
        let mut reader = structured_zstd::decoding::StreamingDecoder::new_with_decoder(item, &mut decoder);
        reader.read_to_end(plain)?;
        Ok(())
    })
}

fn main() {
    common::run(
        "structured-zstd",
        "0.4.3",
        Some(compress),
        decompress,
        Some(compress_records),
        decompress_records,
    );
}
