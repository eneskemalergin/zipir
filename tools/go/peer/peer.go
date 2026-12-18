// Package peer is the command line that Go peers share: --version, compress --level N IN OUT, decompress IN OUT,
// and the record commands compress-records --level N IN OUT and decompress-records IN OUT. A path of - is standard
// input or output.
//
// A record file is a sequence of items, each a little-endian uint32 length followed by that many bytes, with no
// header. The record commands map each item through one encoder or decoder that serves the whole file; an error names
// the item's index.
package peer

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
)

// Item maps one item of a record file. It appends its output to out, which is empty when it is called.
type Item func(item []byte, out *bytes.Buffer) error

// Codec is what a peer brings. CompressItems and DecompressItems make one encoder or decoder for all items of a file.
type Codec struct {
	Compress        func(level int, in io.Reader, out io.Writer) error
	Decompress      func(in io.Reader, out io.Writer) error
	CompressItems   func(level int) (Item, error)
	DecompressItems func() (Item, error)
}

// Pieces copies in to out like io.Copy, in pieces of 64 KiB unless out reads for itself.
func Pieces(out io.Writer, in io.Reader) error {
	_, err := io.CopyBuffer(out, struct{ io.Reader }{in}, make([]byte, 1<<16))
	return err
}

// Run executes the command line. The version it prints is that of module, the import path of the library's module.
func Run(name, module string, codec Codec) {
	if err := run(name, module, codec, os.Args[1:]); err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", name, err)
		os.Exit(1)
	}
}

func run(name, module string, codec Codec, args []string) error {
	switch {
	case len(args) == 1 && args[0] == "--version":
		fmt.Printf("%s %s\n", name, version(module))
		return nil
	case len(args) == 3 && args[0] == "decompress":
		return transfer(args[1], args[2], codec.Decompress)
	case len(args) == 3 && args[0] == "decompress-records":
		item, err := codec.DecompressItems()
		if err != nil {
			return err
		}
		return transfer(args[1], args[2], item.mapRecords)
	case len(args) == 5 && args[1] == "--level" && (args[0] == "compress" || args[0] == "compress-records"):
		level, err := strconv.Atoi(args[2])
		if err != nil {
			return fmt.Errorf("level %q is not a number", args[2])
		}
		if args[0] == "compress" {
			return transfer(args[3], args[4], func(in io.Reader, out io.Writer) error {
				return codec.Compress(level, in, out)
			})
		}
		item, err := codec.CompressItems(level)
		if err != nil {
			return err
		}
		return transfer(args[3], args[4], item.mapRecords)
	}
	return fmt.Errorf("usage: %s --version | compress --level N IN OUT | decompress IN OUT | "+
		"compress-records --level N IN OUT | decompress-records IN OUT", name)
}

func version(module string) string {
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, dep := range info.Deps {
			if dep.Path == module {
				return strings.TrimPrefix(dep.Version, "v")
			}
		}
	}
	return "unknown"
}

func transfer(inPath, outPath string, codec func(in io.Reader, out io.Writer) error) error {
	in, out := os.Stdin, os.Stdout
	var err error
	if inPath != "-" {
		if in, err = os.Open(inPath); err != nil {
			return err
		}
		defer in.Close()
	}
	if outPath != "-" {
		if out, err = os.Create(outPath); err != nil {
			return err
		}
	}
	buffered := bufio.NewWriterSize(out, 1<<16)
	if err = codec(bufio.NewReaderSize(in, 1<<16), buffered); err == nil {
		err = buffered.Flush()
	}
	if outPath != "-" {
		if closed := out.Close(); err == nil {
			err = closed
		}
	}
	return err
}

func (codec Item) mapRecords(in io.Reader, out io.Writer) error {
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
		if uint64(mapped.Len()) > math.MaxUint32 {
			return fmt.Errorf("item %d: output longer than 4 GiB", index)
		}
		binary.LittleEndian.PutUint32(prefix[:], uint32(mapped.Len()))
		if _, err := out.Write(prefix[:]); err != nil {
			return fmt.Errorf("item %d: %w", index, err)
		}
		if _, err := out.Write(mapped.Bytes()); err != nil {
			return fmt.Errorf("item %d: %w", index, err)
		}
	}
}
