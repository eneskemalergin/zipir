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

fn main() {
    common::run("zrip", "0.8.24", Some(compress), decompress);
}
