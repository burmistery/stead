package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/pkg/namespaces"
	"github.com/containerd/containerd/v2/plugins/content/local"
	"github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

func TestFilesystemUsageAndHandler(t *testing.T) {
	usage, err := filesystemUsage(os.TempDir())
	if err != nil {
		t.Fatalf("filesystemUsage: %v", err)
	}
	if usage.CapacityBytes <= 0 || usage.FreeBytes < 0 || usage.UsedBytes < 0 {
		t.Fatalf("некорректная статистика: %+v", usage)
	}
	if usage.UsedBytes+usage.FreeBytes != usage.CapacityBytes {
		t.Fatalf("занято+свободно != всего: %+v", usage)
	}

	oldData, oldImages := guestDiskDataDir, guestDiskImagesDir
	t.Cleanup(func() { guestDiskDataDir, guestDiskImagesDir = oldData, oldImages })
	guestDiskDataDir, guestDiskImagesDir = os.TempDir(), os.TempDir()
	req := httptest.NewRequest(http.MethodGet, "/_stead/diskspace", nil)
	rec := httptest.NewRecorder()
	(&Agent{}).handleDiskSpace(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("код ответа: %d (%s)", rec.Code, rec.Body.String())
	}
	var payload struct {
		Data   apiFilesystemUsage `json:"data"`
		Images apiFilesystemUsage `json:"images"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatalf("разбор ответа: %v", err)
	}
	if payload.Data.CapacityBytes <= 0 || payload.Images.CapacityBytes <= 0 {
		t.Fatalf("пустые размеры дисков: %+v", payload)
	}
}

func TestCleanupIncompleteIngestsRemovesStaleLayer(t *testing.T) {
	root := t.TempDir()
	store, err := local.NewStore(filepath.Join(root, "content"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	ctx := namespaces.WithNamespace(context.Background(), namespace)
	data := []byte("недокачанный слой образа")
	desc := ocispec.Descriptor{
		Digest: digest.FromBytes(data),
		Size:   int64(len(data)),
	}
	ref := "layer-" + desc.Digest.String()
	writer, err := store.Writer(ctx, content.WithRef(ref))
	if err != nil {
		t.Fatalf("Writer: %v", err)
	}
	if _, err := writer.Write(data[:5]); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if err := writer.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	statuses, err := store.ListStatuses(ctx)
	if err != nil || len(statuses) != 1 || statuses[0].Offset != 5 {
		t.Fatalf("ожидался незавершённый ingest со смещением 5: %+v, err=%v", statuses, err)
	}

	cleanupIncompleteIngests(ctx, store, "ghcr.io/team/app:latest", []ocispec.Descriptor{desc})
	statuses, err = store.ListStatuses(ctx)
	if err != nil {
		t.Fatalf("ListStatuses: %v", err)
	}
	if len(statuses) != 0 {
		t.Fatalf("недокачанный ingest не убран: %+v", statuses)
	}

	// Чужой слой (другого образа) cleanup не трогает.
	other := []byte("слой другого образа")
	otherDesc := ocispec.Descriptor{Digest: digest.FromBytes(other), Size: int64(len(other))}
	otherWriter, err := store.Writer(ctx, content.WithRef("layer-"+otherDesc.Digest.String()))
	if err != nil {
		t.Fatalf("Writer other: %v", err)
	}
	if _, err := otherWriter.Write(other[:4]); err != nil {
		t.Fatalf("Write other: %v", err)
	}
	_ = otherWriter.Close()
	cleanupIncompleteIngests(ctx, store, "ghcr.io/team/app:latest", []ocispec.Descriptor{desc})
	statuses, err = store.ListStatuses(ctx)
	if err != nil || len(statuses) != 1 {
		t.Fatalf("чужой ingest должен остаться: %+v, err=%v", statuses, err)
	}
}
