package main

import (
	"io"
	"strings"
	"testing"

	"github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

func TestPullByteProgressLines(t *testing.T) {
	first := []byte("first layer bytes")
	second := []byte("second layer bytes longer")
	d1 := digest.FromBytes(first)
	d2 := digest.FromBytes(second)
	progress := newPullByteProgress()
	progress.setLayers([]ocispec.Descriptor{
		{Digest: d1, Size: int64(len(first))},
		{Digest: d2, Size: int64(len(second))},
	})
	lines := progress.takeLines()
	if len(lines) != 2 {
		t.Fatalf("initial lines = %d, want 2", len(lines))
	}
	if lines[0]["id"] == lines[1]["id"] {
		t.Fatalf("layer ids should differ: %v", lines[0]["id"])
	}
	rc1 := progress.wrapFetch(d1, io.NopCloser(strings.NewReader(string(first))))
	if _, err := io.ReadAll(rc1); err != nil {
		t.Fatalf("read first: %v", err)
	}
	rc2 := progress.wrapFetch(d2, io.NopCloser(strings.NewReader(string(second))))
	if _, err := io.ReadAll(rc2); err != nil {
		t.Fatalf("read second: %v", err)
	}
	lines = progress.takeLines()
	done := 0
	unpack := false
	for _, line := range lines {
		if line["status"] == "Pull complete" {
			done++
		}
		if line["status"] == "распаковываю слои в снапшоты" {
			unpack = true
		}
	}
	if done != 2 || !unpack {
		t.Fatalf("completion lines = %v", lines)
	}
	if len(progress.takeLines()) != 0 {
		t.Fatalf("unexpected extra lines: %v", progress.takeLines())
	}
	if progress.heartbeatStatus("img") != "распаковываю слои img в снапшоты" {
		t.Fatalf("heartbeat = %q", progress.heartbeatStatus("img"))
	}
}

func TestPullByteProgressMarkExistingTransitionsToUnpack(t *testing.T) {
	first := []byte("cached layer")
	second := []byte("not cached layer")
	d1 := digest.FromBytes(first)
	d2 := digest.FromBytes(second)
	progress := newPullByteProgress()
	progress.setLayers([]ocispec.Descriptor{
		{Digest: d1, Size: int64(len(first))},
		{Digest: d2, Size: int64(len(second))},
	})
	// Первая попытка увидела только начальные нули.
	_ = progress.takeLines()
	progress.markExisting(d1)
	lines := progress.takeLines()
	if len(lines) != 1 || lines[0]["status"] != "Pull complete" {
		t.Fatalf("after cached layer: %v", lines)
	}
	if progress.heartbeatStatus("img") != "скачиваю img из реестра" {
		t.Fatalf("heartbeat before all done = %q", progress.heartbeatStatus("img"))
	}
	progress.markExisting(d2)
	lines = progress.takeLines()
	unpack := false
	done := 0
	for _, line := range lines {
		if line["status"] == "Pull complete" {
			done++
		}
		if line["status"] == "распаковываю слои в снапшоты" {
			unpack = true
		}
	}
	if done != 1 || !unpack {
		t.Fatalf("after all cached: %v", lines)
	}
	if progress.heartbeatStatus("img") != "распаковываю слои img в снапшоты" {
		t.Fatalf("heartbeat after all cached = %q", progress.heartbeatStatus("img"))
	}
}
