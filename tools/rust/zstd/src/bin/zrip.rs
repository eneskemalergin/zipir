//! zrip 0.8.24: encoder levels -7 to 4, one thread.

#[path = "../common.rs"]
mod common;

use std::io::{self, BufRead, Write};

fn compress(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut encoder = zrip::FrameEncoder::new(output, level).map_err(common::debug)?;
    io::copy(input, &mut encoder)?;
    let output = encoder.finish().map_err(common::debug)?;
    output.flush()
}

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut reader = zrip::FrameDecoder::new(input);
    io::copy(&mut reader, output).map(|_| ())
}

fn compress_records(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut encoder = zrip::FrameEncoder::new(Vec::new(), level).map_err(common::debug)?;
    common::map_records(input, output, |item, frame| {
        encoder.write_all(item)?;
        *frame = encoder.reset(Vec::new())?;
        Ok(())
    })
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut context = zrip::DecompressContext::new();
    common::map_records(input, output, |item, plain| {
        context.decompress_into(item, plain).map(|_| ()).map_err(common::debug)
    })
}

fn main() {
    common::run(
        "zrip",
        "0.8.24",
        Some(compress),
        decompress,
        Some(compress_records),
        decompress_records,
    );
}
