// Command klauspost-snappy is the klauspost/compress peer for Snappy's framing format: its s2 package, with assembly
// loops, told to write what every Snappy reader takes. Levels 1, 2 and 3 are its default, WriterBetterCompression and
// WriterBestCompression. One goroutine.
package main

import (
	"fmt"

	"github.com/klauspost/compress/s2"
	"zipir-tools/peer"
	"zipir-tools/peer/snappy"
)

func newWriter(level int) (snappy.Writer, error) {
	options := []s2.WriterOption{s2.WriterSnappyCompat(), s2.WriterConcurrency(1)}
	switch level {
	case 1:
	case 2:
		options = append(options, s2.WriterBetterCompression())
	case 3:
		options = append(options, s2.WriterBestCompression())
	default:
		return nil, fmt.Errorf("level %d is not one of 1 to 3", level)
	}
	return s2.NewWriter(nil, options...), nil
}

// The library's own snappy package makes its reader so: chunks of a Snappy stream hold at most 64 KiB.
func newReader() snappy.Reader {
	return s2.NewReader(nil, s2.ReaderMaxBlockSize(64<<10))
}

func main() {
	peer.Run("klauspost-snappy", "github.com/klauspost/compress", snappy.Codec(newWriter, newReader))
}
