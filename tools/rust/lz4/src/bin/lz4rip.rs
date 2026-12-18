//! lz4rip 0.12.23: levels 1, 2 and 3 are its profiles Fast, Standard and Ratio. One thread. Frames have a content
//! checksum and independent blocks, of 64 KiB at level 1 and of 4 MiB above it. An item gets the smallest block size
//! that holds it, up to that of the level.

#[path = "../../../zstd/src/common.rs"]
mod common;

use lz4rip::frame::{BlockSize, FrameDecoder, FrameEncoder, FrameInfo};
use lz4rip::Profile;
use std::io::{self, BufRead, Cursor, Read, Write};

fn encoder<W: Write>(level: i32, above: BlockSize, output: W) -> io::Result<FrameEncoder<W>> {
    let (profile, block_size) = match level {
        1 => (Profile::Fast, BlockSize::Max64KB),
        2 => (Profile::Standard, above),
        3 => (Profile::Ratio, above),
        _ => return Err(io::Error::other(format!("level {level} is not one of 1 to 3"))),
    };
    let info = FrameInfo::new().block_size(block_size).content_checksum(true);
    Ok(FrameEncoder::with_frame_info(info, output).profile(profile))
}

fn compress(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut encoder = encoder(level, BlockSize::Max4MB, output)?;
    common::copy_buffered(input, &mut encoder)?;
    encoder.finish()?.flush()
}

fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    common::copy_buffered(&mut FrameDecoder::new(input), output)
}

fn compress_records(level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut reused = encoder(level, BlockSize::Auto, Vec::new())?;
    common::map_records(input, output, |item, frame| {
        // An encoder that has written a frame writes nothing for an empty item.
        if item.is_empty() {
            *frame = encoder(level, BlockSize::Auto, Vec::new())?.finish()?;
            return Ok(());
        }
        reused.write_all(item)?;
        reused.try_finish()?;
        std::mem::swap(reused.get_mut(), frame);
        Ok(())
    })
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = FrameDecoder::new(Cursor::new(Vec::new()));
    common::map_records(input, output, |item, plain| {
        item.clone_into(decoder.get_mut().get_mut());
        decoder.get_mut().set_position(0);
        decoder.read_to_end(plain).map(|_| ())
    })
}

fn main() {
    common::run(
        "lz4rip",
        "0.12.23",
        Some(compress),
        decompress,
        Some(compress_records),
        decompress_records,
    );
}
