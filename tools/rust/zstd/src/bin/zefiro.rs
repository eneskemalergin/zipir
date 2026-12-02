//! zefiro 1.0.0, a decoder only, with its one-thread setting.

#[path = "../common.rs"]
mod common;

use std::io::{self, BufRead, Write};

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = zefiro::Decoder::new();
    decoder.set_threads(1);
    let mut reader = zefiro::Reader::with_decoder(decoder, input);
    io::copy(&mut reader, output).map(|_| ())
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = zefiro::Decoder::new();
    decoder.set_threads(1);
    common::map_records(input, output, |item, plain| {
        decoder.decompress_into_vec(item, plain).map(|_| ()).map_err(common::other)
    })
}

fn main() {
    common::run("zefiro", "1.0.0", None, decompress, None, decompress_records);
}
