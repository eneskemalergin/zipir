// Command golang-snappy is the golang/snappy peer for Snappy's framing format, with assembly loops. One level, any
// number. One goroutine.
package main

import (
	golang "github.com/golang/snappy"
	"zipir-tools/peer"
	"zipir-tools/peer/snappy"
)

func newWriter(int) (snappy.Writer, error) {
	return golang.NewBufferedWriter(nil), nil
}

func newReader() snappy.Reader {
	return golang.NewReader(nil)
}

func main() {
	peer.Run("golang-snappy", "github.com/golang/snappy", snappy.Codec(newWriter, newReader))
}
