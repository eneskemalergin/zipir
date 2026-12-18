//! lz4_flex 0.14.2 without its safe-encode and safe-decode features, its faster build. One level, any number. One
//! thread. Frames have a content checksum and independent blocks of 64 KiB.

#[path = "../../../zstd/src/common.rs"]
mod common;

use lz4_flex::frame::{BlockSize, FrameDecoder, FrameEncoder, FrameInfo};
use std::io::{self, BufRead, Cursor, Read, Write};

fn encoder<W: Write>(output: W) -> FrameEncoder<W> {
    FrameEncoder::with_frame_info(FrameInfo::new().block_size(BlockSize::Max64KB).content_checksum(true), output)
}

fn compress(_level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut encoder = encoder(output);
    common::copy_buffered(input, &mut encoder)?;
    encoder.finish()?.flush()
}

/// The input of one frame. The crate takes an input that ends between two blocks for a whole frame, so reading past the
/// end is an error here.
struct Frame<R>(R);

impl<R: Read> Read for Frame<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        match self.0.read(buffer)? {
            0 if !buffer.is_empty() => Err(io::Error::other("truncated LZ4 frame")),
            count => Ok(count),
        }
    }
}

/// The decoder ends at every frame's end, so it runs until the input does.
fn decompress(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = FrameDecoder::new(Frame(input));
    loop {
        common::copy_buffered(&mut decoder, output)?;
        if decoder.get_mut().0.fill_buf()?.is_empty() {
            return Ok(());
        }
    }
}

fn compress_records(_level: i32, input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut reused = encoder(Vec::new());
    common::map_records(input, output, |item, frame| {
        // An encoder that has written a frame leaves out the header of an empty one.
        if item.is_empty() {
            *frame = encoder(Vec::new()).finish()?;
            return Ok(());
        }
        reused.write_all(item)?;
        reused.try_finish()?;
        std::mem::swap(reused.get_mut(), frame);
        Ok(())
    })
}

fn decompress_records(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    let mut decoder = FrameDecoder::new(Frame(Cursor::new(Vec::new())));
    common::map_records(input, output, |item, plain| {
        item.clone_into(decoder.get_mut().0.get_mut());
        decoder.get_mut().0.set_position(0);
        decoder.read_to_end(plain).map(|_| ())
    })
}

fn main() {
    common::run(
        "lz4_flex",
        "0.14.2",
        Some(compress),
        decompress,
        Some(compress_records),
        decompress_records,
    );
}
