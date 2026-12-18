//! snap 1.1.2 in Snappy's framing format. One level, any number. One thread. An encoder cannot start another stream, so
//! there is no compress-records. The crate writes nothing at all for no input. The format wants the stream identifier
//! there, and some readers refuse a file without it, so the adapter writes that.

#[path = "../../../zstd/src/common.rs"]
mod common;
#[path = "../reading.rs"]
mod reading;

use snap::{read::FrameDecoder, write::FrameEncoder};
use std::io::{self, BufRead, Cursor, Write};

fn compress(_level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    if input.fill_buf()?.is_empty() {
        return output.write_all(b"\xff\x06\x00\x00sNaPpY");
    }
    let mut encoder = FrameEncoder::new(output);
    common::copy_buffered(input, &mut encoder)?;
    encoder.flush()
}

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    reading::stream(FrameDecoder::new(input), output)
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let decoder = FrameDecoder::new(Cursor::new(Vec::new()));
    reading::records(input, output, decoder, FrameDecoder::get_mut)
}

fn main() {
    common::run("snap", "1.1.2", Some(compress), decompress, None, decompress_records);
}
