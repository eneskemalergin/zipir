// Command pierrec-lz4 is the pierrec/lz4 peer, with assembly loops. Level 0 is the package's default, Fast, and 1 to 9
// are its Level1 to Level9. Frames have a content checksum and independent blocks, of 64 KiB at level 0 and of 4 MiB
// above it. An item of a record file gets the smallest block size that holds it, up to the level's. One goroutine.
package main

import (
	"bytes"
	"fmt"
	"io"

	"github.com/pierrec/lz4/v4"
	"zipir-tools/peer"
)

var levels = [...]lz4.CompressionLevel{lz4.Fast, lz4.Level1, lz4.Level2, lz4.Level3, lz4.Level4, lz4.Level5,
	lz4.Level6, lz4.Level7, lz4.Level8, lz4.Level9}

func newWriter(level int, size lz4.BlockSize) (*lz4.Writer, error) {
	if level < 0 || level >= len(levels) {
		return nil, fmt.Errorf("level %d is not one of 0 to %d", level, len(levels)-1)
	}
	writer := lz4.NewWriter(nil)
	return writer, writer.Apply(lz4.BlockSizeOption(size), lz4.ChecksumOption(true), lz4.ConcurrencyOption(1),
		lz4.CompressionLevelOption(levels[level]))
}

func blockSize(level int) lz4.BlockSize {
	if level == 0 {
		return lz4.Block64Kb
	}
	return lz4.Block4Mb
}

func compress(level int, in io.Reader, out io.Writer) error {
	writer, err := newWriter(level, blockSize(level))
	if err != nil {
		return err
	}
	writer.Reset(out)
	if err := peer.Pieces(writer, in); err != nil {
		return err
	}
	return writer.Close()
}

func decompress(in io.Reader, out io.Writer) error {
	_, err := io.Copy(out, lz4.NewReader(in))
	return err
}

func itemBlockSize(length int, largest lz4.BlockSize) lz4.BlockSize {
	for _, size := range [...]lz4.BlockSize{lz4.Block64Kb, lz4.Block256Kb, lz4.Block1Mb} {
		if length <= int(size) || size == largest {
			return size
		}
	}
	return largest
}

func compressItems(level int) (peer.Item, error) {
	size := lz4.Block64Kb
	writer, err := newWriter(level, size)
	return func(item []byte, out *bytes.Buffer) error {
		writer.Reset(out)
		if wanted := itemBlockSize(len(item), blockSize(level)); wanted != size {
			if err := writer.Apply(lz4.BlockSizeOption(wanted)); err != nil {
				return err
			}
			size = wanted
		}
		if _, err := writer.Write(item); err != nil {
			return err
		}
		return writer.Close()
	}, err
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
	peer.Run("pierrec-lz4", "github.com/pierrec/lz4/v4", peer.Codec{
		Compress:        compress,
		Decompress:      decompress,
		CompressItems:   compressItems,
		DecompressItems: decompressItems,
	})
}
