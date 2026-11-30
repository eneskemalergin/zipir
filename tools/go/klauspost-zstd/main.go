// Command klauspost-zstd is the klauspost/compress zstd peer: --version, compress --level N IN OUT,
// and decompress IN OUT. A path of - is standard input or output. The encoder level maps to one of
// klauspost's four presets through EncoderLevelFromZstd. One goroutine: decoder and encoder
// concurrency 1, to be run with GOMAXPROCS=1.
package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"runtime/debug"
	"strconv"
	"strings"

	"github.com/klauspost/compress/zstd"
)

func fail(err error) {
	fmt.Fprintln(os.Stderr, "klauspost-zstd:", err)
	os.Exit(1)
}

func open(path string, write bool) *os.File {
	if path == "-" {
		if write {
			return os.Stdout
		}
		return os.Stdin
	}
	var f *os.File
	var err error
	if write {
		f, err = os.Create(path)
	} else {
		f, err = os.Open(path)
	}
	if err != nil {
		fail(err)
	}
	return f
}

func closeFile(f *os.File) {
	if f == os.Stdin || f == os.Stdout {
		return
	}
	if err := f.Close(); err != nil {
		fail(err)
	}
}

func version() string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == "github.com/klauspost/compress" {
				return strings.TrimPrefix(dep.Version, "v")
			}
		}
	}
	return "unknown"
}

func decompress(inPath, outPath string) {
	in := open(inPath, false)
	out := open(outPath, true)
	dec, err := zstd.NewReader(bufio.NewReaderSize(in, 1<<16), zstd.WithDecoderConcurrency(1))
	if err != nil {
		fail(err)
	}
	w := bufio.NewWriterSize(out, 1<<16)
	if _, err := io.Copy(w, dec); err != nil {
		fail(err)
	}
	if err := w.Flush(); err != nil {
		fail(err)
	}
	dec.Close()
	closeFile(out)
	closeFile(in)
}

func compress(levelText, inPath, outPath string) {
	level, err := strconv.Atoi(levelText)
	if err != nil {
		fail(fmt.Errorf("level %q is not a number", levelText))
	}
	in := open(inPath, false)
	out := open(outPath, true)
	w := bufio.NewWriterSize(out, 1<<16)
	enc, err := zstd.NewWriter(w,
		zstd.WithEncoderLevel(zstd.EncoderLevelFromZstd(level)),
		zstd.WithEncoderConcurrency(1),
		zstd.WithEncoderCRC(true))
	if err != nil {
		fail(err)
	}
	if _, err := io.Copy(enc, bufio.NewReaderSize(in, 1<<16)); err != nil {
		fail(err)
	}
	if err := enc.Close(); err != nil {
		fail(err)
	}
	if err := w.Flush(); err != nil {
		fail(err)
	}
	closeFile(out)
	closeFile(in)
}

func main() {
	args := os.Args
	switch {
	case len(args) == 2 && args[1] == "--version":
		fmt.Printf("klauspost-zstd %s\n", version())
	case len(args) == 4 && args[1] == "decompress":
		decompress(args[2], args[3])
	case len(args) == 6 && args[1] == "compress" && args[2] == "--level":
		compress(args[3], args[4], args[5])
	default:
		fail(fmt.Errorf("usage: klauspost-zstd --version | compress --level N IN OUT | decompress IN OUT"))
	}
}
