//! Command line shared by Rust peers: `--version`, `compress --level N IN OUT` (streaming encode),
//! `decompress IN OUT` (streaming decode), and the record commands `compress-records --level N IN OUT` and
//! `decompress-records IN OUT`. A path of `-` is standard input or output. Each peer passes its codec to `run`;
//! a peer without an encoder passes `None` and fails `compress` and `compress-records`.
//!
//! A record file is a sequence of items, each a little-endian u32 length followed by that many bytes, with no
//! header. `compress-records` turns each input item into one compressed item of the peer's format, and
//! `decompress-records` turns each compressed item back into its plaintext. An error names the item's index.

use std::fs::File;
use std::io::{self, BufRead, BufReader, BufWriter, Read, Write};

pub type Compress = fn(i32, &mut dyn BufRead, &mut dyn Write) -> io::Result<()>;
pub type Decompress = fn(&mut dyn BufRead, &mut dyn Write) -> io::Result<()>;

pub fn other<E: std::fmt::Display>(error: E) -> io::Error {
    io::Error::other(error.to_string())
}

#[allow(dead_code)]
pub fn debug<E: std::fmt::Debug>(error: E) -> io::Error {
    io::Error::other(format!("{error:?}"))
}

/// Writes `input` to `output` straight out of the buffer of `input`; `io::copy` would take it through one of 8 KiB.
#[allow(dead_code)]
pub fn copy_buffered(input: &mut dyn BufRead, output: &mut dyn Write) -> io::Result<()> {
    loop {
        let piece = match input.fill_buf() {
            Ok(piece) => piece,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };
        if piece.is_empty() {
            return Ok(());
        }
        output.write_all(piece)?;
        let written = piece.len();
        input.consume(written);
    }
}

fn at_item(index: usize, error: impl std::fmt::Display) -> io::Error {
    io::Error::other(format!("item {index}: {error}"))
}

/// Reads the item at `index` into `item`. `Ok(false)` at the end of the record file.
fn read_record(input: &mut dyn BufRead, index: usize, item: &mut Vec<u8>) -> io::Result<bool> {
    let mut prefix = [0u8; 4];
    let mut filled = 0;
    while filled < prefix.len() {
        match input.read(&mut prefix[filled..]) {
            Ok(0) => break,
            Ok(count) => filled += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(at_item(index, error)),
        }
    }
    if filled == 0 {
        return Ok(false);
    }
    if filled < prefix.len() {
        return Err(at_item(index, "truncated length"));
    }
    let length = u64::from(u32::from_le_bytes(prefix));
    item.clear();
    let read = (&mut *input)
        .take(length)
        .read_to_end(item)
        .map_err(|error| at_item(index, error))?;
    if (read as u64) < length {
        return Err(at_item(index, format!("truncated body: {read} of {length} bytes")));
    }
    Ok(true)
}

fn write_record(output: &mut dyn Write, bytes: &[u8]) -> io::Result<()> {
    let length = u32::try_from(bytes.len()).map_err(|_| io::Error::other("item longer than 4 GiB"))?;
    output.write_all(&length.to_le_bytes())?;
    output.write_all(bytes)
}

/// Passes each item of the record file `input` to `codec`, which fills the buffer it is given with the
/// item's output (the buffer is cleared first), and writes those outputs as the record file `output`.
/// The codec keeps its context across calls, so one context serves every item of the file.
pub fn map_records(
    input: &mut dyn BufRead,
    output: &mut dyn Write,
    mut codec: impl FnMut(&[u8], &mut Vec<u8>) -> io::Result<()>,
) -> io::Result<()> {
    let mut item = Vec::new();
    let mut mapped = Vec::new();
    let mut index = 0;
    while read_record(input, index, &mut item)? {
        mapped.clear();
        codec(&item, &mut mapped).map_err(|error| at_item(index, error))?;
        write_record(output, &mapped).map_err(|error| at_item(index, error))?;
        index += 1;
    }
    Ok(())
}

fn open_input(path: &str) -> io::Result<Box<dyn BufRead>> {
    if path == "-" {
        Ok(Box::new(BufReader::with_capacity(1 << 16, io::stdin())))
    } else {
        Ok(Box::new(BufReader::with_capacity(1 << 16, File::open(path)?)))
    }
}

fn open_output(path: &str) -> io::Result<Box<dyn Write>> {
    if path == "-" {
        Ok(Box::new(BufWriter::with_capacity(1 << 16, io::stdout())))
    } else {
        Ok(Box::new(BufWriter::with_capacity(1 << 16, File::create(path)?)))
    }
}

fn transfer(
    input: &str,
    output: &str,
    codec: impl FnOnce(&mut dyn BufRead, &mut dyn Write) -> io::Result<()>,
) -> io::Result<()> {
    let mut input = open_input(input)?;
    let mut output = open_output(output)?;
    codec(&mut *input, &mut *output)?;
    output.flush()
}

fn encode(name: &str, codec: Option<Compress>, level: &str, input: &str, output: &str) -> io::Result<()> {
    match (codec, level.parse::<i32>()) {
        (Some(codec), Ok(level)) => transfer(input, output, |i, o| codec(level, i, o)),
        (None, _) => Err(io::Error::other(format!("{name} has no encoder"))),
        (Some(_), Err(error)) => Err(other(format!("level {level}: {error}"))),
    }
}

pub fn run(
    name: &str,
    version: &str,
    compress: Option<Compress>,
    decompress: Decompress,
    compress_records: Option<Compress>,
    decompress_records: Decompress,
) {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        ["--version"] => {
            println!("{name} {version}");
            Ok(())
        }
        ["decompress", input, output] => transfer(input, output, decompress),
        ["compress", "--level", level, input, output] => encode(name, compress, level, input, output),
        ["compress-records", "--level", level, input, output] => {
            encode(name, compress_records, level, input, output)
        }
        ["decompress-records", input, output] => transfer(input, output, decompress_records),
        _ => Err(io::Error::other(format!(
            "usage: {name} --version | compress --level N IN OUT | decompress IN OUT | \
             compress-records --level N IN OUT | decompress-records IN OUT"
        ))),
    };
    if let Err(error) = result {
        eprintln!("{name}: {error}");
        std::process::exit(1);
    }
}
