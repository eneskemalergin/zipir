//! Zebrac adapter for zflate, a full-buffer DEFLATE library that follows libdeflate's design. Installed twice: as
//! `zflate-zlib` it writes and reads one zlib stream; as `zflate-bgzf` it writes BGZF blocks of 65,280 input bytes
//! each, as bgzip does, ending in the EOF block, and reads any BGZF file block by block into one reused buffer,
//! checking each block's CRC-32 and size. The whole input is read before the timed codec work, as with the other
//! full-buffer peers; zlib decode takes `--expected-output-bytes` so it decodes into one buffer of the exact size.
//! zflate does not report how much input a zlib stream used, so trailing data is refused when the stream's Adler-32
//! is not the input's last four bytes.

use std::env;
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;
use std::process;
use zflate::{CompressionLevel, Compressor, Decompressor, DecompressionError};

const VERSION: &str = "1.0.0";
const BLOCK_INPUT: usize = 65280;
const MAX_BLOCK: usize = 65536;
const BGZF_EOF: [u8; 28] = [
    0x1f, 0x8b, 0x08, 0x04, 0, 0, 0, 0, 0, 0xff, 0x06, 0, b'B', b'C', 0x02, 0, 0x1b, 0, 0x03, 0, 0, 0, 0, 0, 0, 0, 0,
    0,
];

#[derive(Clone, Copy, PartialEq)]
enum Format {
    Zlib,
    Bgzf,
}

impl Format {
    fn name(self) -> &'static str {
        match self {
            Format::Zlib => "zflate-zlib",
            Format::Bgzf => "zflate-bgzf",
        }
    }
}

fn main() {
    if let Err(err) = run() {
        eprintln!("{err}");
        process::exit(1);
    }
}

fn format() -> Result<Format, String> {
    let argv0 = env::args().next().unwrap_or_default();
    let name = Path::new(&argv0).file_name().and_then(|n| n.to_str()).unwrap_or("");
    match name {
        "zflate-zlib" => Ok(Format::Zlib),
        "zflate-bgzf" => Ok(Format::Bgzf),
        _ => Err(format!("run as zflate-zlib or zflate-bgzf, not {name}")),
    }
}

fn run() -> Result<(), String> {
    let format = format()?;
    let args = env::args().skip(1).collect::<Vec<_>>();
    let args = args.iter().map(String::as_str).collect::<Vec<_>>();
    match args.as_slice() {
        ["--version"] => println!("{} {VERSION}", format.name()),
        ["compress", "--level", level, input, output] => {
            let level = level.parse::<u8>().ok().and_then(CompressionLevel::new).ok_or_else(|| usage(format))?;
            let data = read_all(input)?;
            let out = match format {
                Format::Zlib => compress_zlib(&data, level)?,
                Format::Bgzf => compress_bgzf(&data, level)?,
            };
            write_all(output, &out)?;
        }
        ["decompress", input, output] => decompress(format, input, output, None)?,
        ["decompress", "--expected-output-bytes", n, input, output] => {
            let n = n.parse::<usize>().map_err(|_| usage(format))?;
            decompress(format, input, output, Some(n))?;
        }
        _ => return Err(usage(format)),
    }
    Ok(())
}

fn compress_zlib(data: &[u8], level: CompressionLevel) -> Result<Vec<u8>, String> {
    let mut out = vec![0u8; zflate::zlib_compress_bound(data.len())];
    let n = Compressor::new(level).zlib_compress(data, &mut out).map_err(|e| e.to_string())?;
    out.truncate(n);
    Ok(out)
}

fn compress_bgzf(data: &[u8], level: CompressionLevel) -> Result<Vec<u8>, String> {
    let mut compressor = Compressor::new(level);
    let mut out = Vec::with_capacity(data.len() / 2 + BGZF_EOF.len());
    let mut body = vec![0u8; zflate::deflate_compress_bound(BLOCK_INPUT)];
    for chunk in data.chunks(BLOCK_INPUT) {
        let n = compressor.deflate_compress(chunk, &mut body).map_err(|e| e.to_string())?;
        let bsize = 18 + n + 8;
        if bsize > MAX_BLOCK {
            return Err(format!("a block compressed to {bsize} bytes, over the BGZF limit of {MAX_BLOCK}"));
        }
        out.extend_from_slice(&[0x1f, 0x8b, 0x08, 0x04, 0, 0, 0, 0, 0, 0xff, 0x06, 0, b'B', b'C', 0x02, 0]);
        out.extend_from_slice(&((bsize - 1) as u16).to_le_bytes());
        out.extend_from_slice(&body[..n]);
        out.extend_from_slice(&zflate::crc32(0, chunk).to_le_bytes());
        out.extend_from_slice(&(chunk.len() as u32).to_le_bytes());
    }
    out.extend_from_slice(&BGZF_EOF);
    Ok(out)
}

fn decompress(format: Format, input: &str, output: &str, expected: Option<usize>) -> Result<(), String> {
    let data = read_all(input)?;
    let mut decompressor = Decompressor::new();
    match format {
        Format::Zlib => {
            let mut size = expected.unwrap_or_else(|| data.len().saturating_mul(4).max(4096));
            loop {
                let mut out = vec![0u8; size];
                match decompressor.zlib_decompress(&data, &mut out) {
                    Ok(n) if trailer_at_end(&data, &out[..n]) => return write_all(output, &out[..n]),
                    Ok(_) => return Err("trailing data after the zlib stream".into()),
                    Err(DecompressionError::InsufficientSpace) if expected.is_none() => size *= 2,
                    Err(e) => return Err(e.to_string()),
                }
            }
        }
        Format::Bgzf => {
            let mut sink = open_out(output)?;
            let mut block = vec![0u8; MAX_BLOCK];
            let mut at = 0;
            while at < data.len() {
                let (body, crc, isize, next) = bgzf_block(&data, at)?;
                let n = decompressor.deflate_decompress(body, &mut block[..isize]).map_err(|e| e.to_string())?;
                if n != isize || zflate::crc32(0, &block[..n]) != crc {
                    return Err(format!("BGZF block at {at}: size or CRC-32 mismatch"));
                }
                sink.write_all(&block[..n]).map_err(|e| e.to_string())?;
                at = next;
            }
            sink.flush().map_err(|e| e.to_string())
        }
    }
}

fn trailer_at_end(data: &[u8], plain: &[u8]) -> bool {
    data.len() >= 4 && data[data.len() - 4..] == zflate::adler32(1, plain).to_be_bytes()
}

fn bgzf_block(data: &[u8], at: usize) -> Result<(&[u8], u32, usize, usize), String> {
    let bad = || format!("not a BGZF block at {at}");
    let head = data.get(at..at + 12).ok_or_else(bad)?;
    if head[0..4] != [0x1f, 0x8b, 0x08, 0x04] {
        return Err(bad());
    }
    let xlen = u16::from_le_bytes([head[10], head[11]]) as usize;
    let extra = data.get(at + 12..at + 12 + xlen).ok_or_else(bad)?;
    let mut bsize = None;
    let mut i = 0;
    while i + 4 <= extra.len() {
        let len = u16::from_le_bytes([extra[i + 2], extra[i + 3]]) as usize;
        if extra[i] == b'B' && extra[i + 1] == b'C' && len == 2 && i + 6 <= extra.len() {
            bsize = Some(u16::from_le_bytes([extra[i + 4], extra[i + 5]]) as usize + 1);
        }
        i += 4 + len;
    }
    let bsize = bsize.ok_or_else(bad)?;
    let block = data.get(at..at + bsize).ok_or_else(bad)?;
    if bsize < 12 + xlen + 8 {
        return Err(bad());
    }
    let trailer = &block[bsize - 8..];
    let crc = u32::from_le_bytes([trailer[0], trailer[1], trailer[2], trailer[3]]);
    let isize = u32::from_le_bytes([trailer[4], trailer[5], trailer[6], trailer[7]]) as usize;
    if isize > MAX_BLOCK {
        return Err(bad());
    }
    Ok((&block[12 + xlen..bsize - 8], crc, isize, at + bsize))
}

fn read_all(path: &str) -> Result<Vec<u8>, String> {
    let mut data = Vec::new();
    if path == "-" {
        io::stdin().read_to_end(&mut data).map_err(|e| e.to_string())?;
    } else {
        File::open(path).and_then(|mut f| f.read_to_end(&mut data)).map_err(|e| e.to_string())?;
    }
    Ok(data)
}

fn open_out(path: &str) -> Result<Box<dyn Write>, String> {
    if path == "-" {
        return Ok(Box::new(io::BufWriter::new(io::stdout())));
    }
    File::create(path).map(|f| Box::new(io::BufWriter::new(f)) as Box<dyn Write>).map_err(|e| e.to_string())
}

fn write_all(path: &str, bytes: &[u8]) -> Result<(), String> {
    let mut sink = open_out(path)?;
    sink.write_all(bytes).and_then(|_| sink.flush()).map_err(|e| e.to_string())
}

fn usage(format: Format) -> String {
    let name = format.name();
    format!(
        "usage: {name} --version\n       {name} compress --level N IN OUT\n       \
         {name} decompress [--expected-output-bytes N] IN OUT"
    )
}
