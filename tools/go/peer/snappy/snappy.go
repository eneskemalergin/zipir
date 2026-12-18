// Package snappy makes a peer of a library that writes Snappy's framing format with the Writer and Reader of
// golang/snappy, as klauspost/compress does too. One writer or reader serves all items of a record file.
//
// Both libraries write nothing at all for no input. The format wants the stream identifier there, and some readers
// refuse a file without it, so the adapter writes that in their place.
package snappy

import (
	"bytes"
	"io"

	"zipir-tools/peer"
)

const identifier = "\xff\x06\x00\x00sNaPpY"

type Writer interface {
	io.WriteCloser
	Reset(io.Writer)
}

type Reader interface {
	io.Reader
	Reset(io.Reader)
}

type counted struct {
	io.Writer
	count int64
}

func (c *counted) Write(piece []byte) (int, error) {
	n, err := c.Writer.Write(piece)
	c.count += int64(n)
	return n, err
}

// closed ends the stream in writer. If the library has made nothing of it, the identifier stands for the empty stream.
func closed(writer Writer, made *counted) error {
	if err := writer.Close(); err != nil || made.count > 0 {
		return err
	}
	_, err := io.WriteString(made, identifier)
	return err
}

// Codec is the peer of a library, given how it makes a writer for a level and a reader.
func Codec(newWriter func(level int) (Writer, error), newReader func() Reader) peer.Codec {
	return peer.Codec{
		Compress: func(level int, in io.Reader, out io.Writer) error {
			writer, err := newWriter(level)
			if err != nil {
				return err
			}
			made := &counted{Writer: out}
			writer.Reset(made)
			if err := peer.Pieces(writer, in); err != nil {
				return err
			}
			return closed(writer, made)
		},
		// In pieces of 64 KiB, the most a chunk holds; out would read in smaller ones if it were asked to.
		Decompress: func(in io.Reader, out io.Writer) error {
			reader := newReader()
			reader.Reset(in)
			return peer.Pieces(struct{ io.Writer }{out}, reader)
		},
		CompressItems: func(level int) (peer.Item, error) {
			writer, err := newWriter(level)
			return func(item []byte, out *bytes.Buffer) error {
				made := &counted{Writer: out}
				writer.Reset(made)
				if _, err := writer.Write(item); err != nil {
					return err
				}
				return closed(writer, made)
			}, err
		},
		DecompressItems: func() (peer.Item, error) {
			reader := newReader()
			return func(item []byte, out *bytes.Buffer) error {
				reader.Reset(bytes.NewReader(item))
				_, err := out.ReadFrom(reader)
				return err
			}, nil
		},
	}
}
