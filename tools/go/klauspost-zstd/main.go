// Command klauspost-zstd is the klauspost/compress zstd peer: --version, compress --level N IN OUT,
// and decompress IN OUT, plus the record commands compress-records --level N IN OUT and
// decompress-records IN OUT. A path of - is standard input or output. The encoder level maps to one of
// klauspost's four presets through EncoderLevelFromZstd. One goroutine: decoder and encoder
// concurrency 1, to be run with GOMAXPROCS=1.
//
// A record file is a sequence of items, each a little-endian uint32 length followed by that many bytes,
// with no header. The record commands map each item through one encoder or decoder that is reset
// between items; an error names the item's index.
package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"math"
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

// mapRecords reads the records of in and passes each item to codec, which appends the item's output to
// dst (dst is empty when codec is called). Each output is written to out as a record.
func mapRecords(in io.Reader, out io.Writer, codec func(item []byte, dst *bytes.Buffer) error) error {
	var item, mapped bytes.Buffer
	var prefix [4]byte
	for index := 0; ; index++ {
		_, err := io.ReadFull(in, prefix[:])
		if err == io.EOF {
			return nil
		}
		if err == io.ErrUnexpectedEOF {
			return fmt.Errorf("item %d: truncated length", index)
		}
		if err != nil {
			return fmt.Errorf("item %d: %w", index, err)
		}
		size := int64(binary.LittleEndian.Uint32(prefix[:]))
		item.Reset()
		got, err := io.CopyN(&item, in, size)
		if err != nil && err != io.EOF {
			return fmt.Errorf("item %d: %w", index, err)
		}
		if got < size {
			return fmt.Errorf("item %d: truncated body: %d of %d bytes", index, got, size)
		}
		mapped.Reset()
		if err := codec(item.Bytes(), &mapped); err != nil {
			return fmt.Errorf("item %d: %w", index, err)
		}
		if err := writeRecord(out, mapped.Bytes()); err != nil {
			return fmt.Errorf("item %d: %w", index, err)
		}
	}
}

func writeRecord(out io.Writer, b []byte) error {
	if uint64(len(b)) > math.MaxUint32 {
		return fmt.Errorf("item longer than 4 GiB")
	}
	var prefix [4]byte
	binary.LittleEndian.PutUint32(prefix[:], uint32(len(b)))
	if _, err := out.Write(prefix[:]); err != nil {
		return err
	}
	_, err := out.Write(b)
	return err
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

func compressRecords(levelText, inPath, outPath string) {
	level, err := strconv.Atoi(levelText)
	if err != nil {
		fail(fmt.Errorf("level %q is not a number", levelText))
	}
	in := open(inPath, false)
	out := open(outPath, true)
	w := bufio.NewWriterSize(out, 1<<16)
	enc, err := zstd.NewWriter(nil,
		zstd.WithEncoderLevel(zstd.EncoderLevelFromZstd(level)),
		zstd.WithEncoderConcurrency(1),
		zstd.WithEncoderCRC(true))
	if err != nil {
		fail(err)
	}
	err = mapRecords(bufio.NewReaderSize(in, 1<<16), w, func(item []byte, dst *bytes.Buffer) error {
		enc.Reset(dst)
		if _, err := enc.Write(item); err != nil {
			return err
		}
		return enc.Close()
	})
	if err != nil {
		fail(err)
	}
	if err := w.Flush(); err != nil {
		fail(err)
	}
	closeFile(out)
	closeFile(in)
}

func decompressRecords(inPath, outPath string) {
	in := open(inPath, false)
	out := open(outPath, true)
	dec, err := zstd.NewReader(nil, zstd.WithDecoderConcurrency(1))
	if err != nil {
		fail(err)
	}
	w := bufio.NewWriterSize(out, 1<<16)
	err = mapRecords(bufio.NewReaderSize(in, 1<<16), w, func(item []byte, dst *bytes.Buffer) error {
		if err := dec.Reset(bytes.NewReader(item)); err != nil {
			return err
		}
		_, err := io.Copy(dst, dec)
		return err
	})
	if err != nil {
		fail(err)
	}
	if err := w.Flush(); err != nil {
		fail(err)
	}
	dec.Close()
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
	case len(args) == 4 && args[1] == "decompress-records":
		decompressRecords(args[2], args[3])
	case len(args) == 6 && args[1] == "compress-records" && args[2] == "--level":
		compressRecords(args[3], args[4], args[5])
	default:
		fail(fmt.Errorf("usage: klauspost-zstd --version | compress --level N IN OUT | decompress IN OUT | compress-records --level N IN OUT | decompress-records IN OUT"))
	}
}
