//! snipsnap in Snappy's framing format, decoding only: its frame writer stores every chunk as it is. The fast decoder is
//! not in a published crate yet, so this is a commit of its repository. One thread.

#[path = "../../../zstd/src/common.rs"]
mod common;
#[path = "../reading.rs"]
mod reading;

use snipsnap::read::FrameDecoder;
use std::io::{self, BufRead, Cursor, Write};

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    reading::stream(FrameDecoder::new(input), output)
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let decoder = FrameDecoder::new(Cursor::new(Vec::new()));
    reading::records(input, output, decoder, FrameDecoder::get_mut)
}

fn main() {
    common::run("snipsnap", "0.0.2+08c10d2", None, decompress, None, decompress_records);
}
