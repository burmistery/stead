package main

import (
	"io"
	"strings"
	"testing"
	"time"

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
		if strings.HasPrefix(line["status"].(string), "распаковываю слои") {
			unpack = true
		}
	}
	if done != 2 || !unpack {
		t.Fatalf("completion lines = %v", lines)
	}
	if len(progress.takeLines()) != 0 {
		t.Fatalf("unexpected extra lines: %v", progress.takeLines())
	}
	if got := progress.heartbeatStatus("img"); !strings.HasPrefix(got, "распаковываю слои") {
		t.Fatalf("heartbeat = %q", got)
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
		if strings.HasPrefix(line["status"].(string), "распаковываю слои") {
			unpack = true
		}
	}
	if done != 1 || !unpack {
		t.Fatalf("after all cached: %v", lines)
	}
	if got := progress.heartbeatStatus("img"); !strings.HasPrefix(got, "распаковываю слои") {
		t.Fatalf("heartbeat after all cached = %q", got)
	}
}

func TestPullByteProgressUnpackCountsAndETA(t *testing.T) {
	first := []byte("layer one")
	second := []byte("layer two")
	d1 := digest.FromBytes(first)
	d2 := digest.FromBytes(second)
	progress := newPullByteProgress()
	progress.setLayers([]ocispec.Descriptor{
		{Digest: d1, Size: int64(len(first))},
		{Digest: d2, Size: int64(len(second))},
	})
	chain := layerChainIDs([]digest.Digest{d1, d2})
	if len(chain) != 2 || chain[0] != d1.String() {
		t.Fatalf("chain ids = %v", chain)
	}
	progress.setChainIDs(chain)
	progress.markExisting(d1)
	progress.markExisting(d2)
	lines := progress.takeLines()
	if len(lines) == 0 {
		t.Fatal("no lines after all downloaded")
	}
	last := lines[len(lines)-1]["status"].(string)
	if last != "распаковываю слои: 0 из 2, прошло 0:00" {
		t.Fatalf("unpack start status = %q", last)
	}
	progress.setUnpacked(1)
	status := progress.unpackStatus(time.Now().Add(30 * time.Second))
	if !strings.HasPrefix(status, "распаковываю слои: 1 из 2, прошло ") || !strings.Contains(status, "~осталось") {
		t.Fatalf("unpack status = %q", status)
	}
	progress.setUnpacked(2)
	if got := progress.heartbeatStatus("img"); strings.Contains(got, "~осталось") {
		t.Fatalf("finished unpack should not show eta: %q", got)
	}
	if progress.unpackedCount() != 2 || len(progress.chainIDList()) != 2 {
		t.Fatalf("unpacked=%d chains=%d", progress.unpackedCount(), len(progress.chainIDList()))
	}
}
