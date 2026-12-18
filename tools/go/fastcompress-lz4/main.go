// Command fastcompress-lz4 is the LZ4 peer of vahid-sohrabloo/fastcompress, liblz4's coder in Go with assembly loops.
// Streams go through the package's frame writer and reader, record files through one frame context. Frames have a
// content checksum and independent blocks, of 64 KiB at level 1 and of 4 MiB above it. An item gets the smallest block
// size that holds it, up to that of the level. The package starts no goroutines unless it is told to.
package main

import (
	"bytes"
	"io"

	"github.com/vahid-sohrabloo/fastcompress/lz4"
	"zipir-tools/peer"
)

func preferences(level int) lz4.Preferences {
	size := lz4.Block4MB
	if level == 1 {
		size = lz4.Block64KB
	}
	return lz4.Preferences{
		FrameInfo:        lz4.FrameInfo{BlockSizeID: size, BlockIndependent: true, ContentChecksum: true},
		CompressionLevel: level,
	}
}

func compress(level int, in io.Reader, out io.Writer) error {
	writer := lz4.NewWriter(out, lz4.WithPreferences(preferences(level)))
	if err := peer.Pieces(writer, in); err != nil {
		return err
	}
	return writer.Close()
}

func decompress(in io.Reader, out io.Writer) error {
	_, err := io.Copy(out, lz4.NewReader(in))
	return err
}

func compressItems(level int) (peer.Item, error) {
	context, wanted := new(lz4.FrameCompressor), preferences(level)
	return func(item []byte, out *bytes.Buffer) error {
		bound := lz4.CompressFrameBound(len(item), &wanted)
		out.Grow(bound)
		frame := out.AvailableBuffer()[:bound]
		size, err := context.CompressFrame(frame, item, &wanted)
		if err != nil {
			return err
		}
		out.Write(frame[:size])
		return nil
	}, nil
}

func decompressItems() (peer.Item, error) {
	reader := lz4.NewReader(nil)
	return func(item []byte, out *bytes.Buffer) error {
		reader.Reset(bytes.NewReader(item))
		_, err := io.Copy(out, reader)
		return err
	}, nil
}

func main() {
	peer.Run("fastcompress-lz4", "github.com/vahid-sohrabloo/fastcompress", peer.Codec{
		Compress:        compress,
		Decompress:      decompress,
		CompressItems:   compressItems,
		DecompressItems: decompressItems,
	})
}
