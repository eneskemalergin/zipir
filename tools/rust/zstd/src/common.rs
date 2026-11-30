//! Command line shared by the Rust zstd peers: `--version`, `compress --level N IN OUT` (streaming encode),
//! and `decompress IN OUT` (streaming decode). A path of `-` is standard input or output. Each peer passes
//! its codec to `run`; a peer without an encoder passes `None` and fails `compress`.

use std::fs::File;
use std::io::{self, BufRead, BufReader, BufWriter, Write};

pub type Compress = fn(i32, &mut dyn BufRead, &mut dyn Write) -> io::Result<()>;
pub type Decompress = fn(&mut dyn BufRead, &mut dyn Write) -> io::Result<()>;

pub fn other<E: std::fmt::Display>(error: E) -> io::Error {
    io::Error::other(error.to_string())
}

#[allow(dead_code)]
pub fn debug<E: std::fmt::Debug>(error: E) -> io::Error {
    io::Error::other(format!("{error:?}"))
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

pub fn run(name: &str, version: &str, compress: Option<Compress>, decompress: Decompress) {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let result = match args.as_slice() {
        ["--version"] => {
            println!("{name} {version}");
            Ok(())
        }
        ["decompress", input, output] => transfer(input, output, decompress),
        ["compress", "--level", level, input, output] => match (compress, level.parse::<i32>()) {
            (Some(codec), Ok(level)) => transfer(input, output, |i, o| codec(level, i, o)),
            (None, _) => Err(io::Error::other(format!("{name} has no encoder"))),
            (Some(_), Err(error)) => Err(other(format!("level {level}: {error}"))),
        },
        _ => Err(io::Error::other(format!(
            "usage: {name} --version | compress --level N IN OUT | decompress IN OUT"
        ))),
    };
    if let Err(error) = result {
        eprintln!("{name}: {error}");
        std::process::exit(1);
    }
}
