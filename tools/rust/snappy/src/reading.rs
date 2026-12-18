//! Reading with a decoder of Snappy's framing format: whole streams, and record files with one decoder for all items.

use crate::common;
use std::io::{self, BufRead, Cursor, Read, Write};

/// A chunk holds at most 64 KiB, and a decoder writes it straight into a buffer that has room for all of it.
pub fn stream(mut decoder: impl Read, output: &mut dyn Write) -> io::Result<()> {
    let mut piece = vec![0; 1 << 16];
    loop {
        match decoder.read(&mut piece)? {
            0 => return Ok(()),
            count => output.write_all(&piece[..count])?,
        }
    }
}

/// `source` gives access to what `decoder` reads. A decoder takes the identifier of the next stream like a chunk.
pub fn records<D: Read>(
    input: &mut dyn BufRead,
    output: &mut dyn Write,
    mut decoder: D,
    source: fn(&mut D) -> &mut Cursor<Vec<u8>>,
) -> io::Result<()> {
    common::map_records(input, output, |item, plain| {
        item.clone_into(source(&mut decoder).get_mut());
        source(&mut decoder).set_position(0);
        decoder.read_to_end(plain).map(|_| ())
    })
}
