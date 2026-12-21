package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"sync"

	"github.com/containerd/containerd/v2/core/remotes"
	"github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

// pullByteProgress считает прочитанные из реестра байты слоёв по мере того,
// как containerd тянет их через обёрнутый Fetcher. Готового колбэка прогресса
// в containerd v2.0.10 нет, поэтому считаем на чтении тела слоя.
type pullByteProgress struct {
	mu        sync.Mutex
	layers    map[digest.Digest]*pullLayerProgress
	order     []digest.Digest
	total     int64
	allDone   bool
	reported  bool
	startedAt bool
}

type pullLayerProgress struct {
	id             string
	total          int64
	downloaded     int64
	done           bool
	sentDownloaded int64
	sentDone       bool
}

func newPullByteProgress() *pullByteProgress {
	return &pullByteProgress{layers: make(map[digest.Digest]*pullLayerProgress)}
}

func shortDigest(value string) string {
	value = strings.TrimPrefix(value, "sha256:")
	if len(value) > 12 {
		value = value[:12]
	}
	return value
}

func (p *pullByteProgress) setLayers(layers []ocispec.Descriptor) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.order) > 0 {
		return
	}
	for _, layer := range layers {
		if layer.Digest == "" || layer.Size <= 0 {
			continue
		}
		if _, exists := p.layers[layer.Digest]; exists {
			continue
		}
		item := &pullLayerProgress{
			id:             shortDigest(layer.Digest.String()),
			total:          layer.Size,
			sentDownloaded: -1,
		}
		p.layers[layer.Digest] = item
		p.order = append(p.order, layer.Digest)
		p.total += layer.Size
	}
}

func (p *pullByteProgress) wrapFetch(dg digest.Digest, rc io.ReadCloser) io.ReadCloser {
	p.mu.Lock()
	layer, ok := p.layers[dg]
	p.mu.Unlock()
	if !ok {
		return rc
	}
	return &progressReadCloser{ReadCloser: rc, layer: layer, progress: p}
}

type progressReadCloser struct {
	io.ReadCloser
	layer    *pullLayerProgress
	progress *pullByteProgress
}

func (r *progressReadCloser) Read(buf []byte) (int, error) {
	n, err := r.ReadCloser.Read(buf)
	if n > 0 {
		r.progress.add(r.layer, int64(n))
	}
	if err == io.EOF {
		r.progress.markDone(r.layer)
	}
	return n, err
}

func (p *pullByteProgress) add(layer *pullLayerProgress, n int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if layer.done {
		return
	}
	layer.downloaded += n
	if layer.total > 0 && layer.downloaded > layer.total {
		layer.downloaded = layer.total
	}
	p.updateAllDoneLocked()
}

func (p *pullByteProgress) markDone(layer *pullLayerProgress) {
	p.mu.Lock()
	defer p.mu.Unlock()
	layer.done = true
	if layer.total > 0 {
		layer.downloaded = layer.total
	}
	layer.sentDownloaded = layer.downloaded
	p.updateAllDoneLocked()
}

// markExisting отмечает слой, блоб которого уже лежит в content store
// containerd (например, после прерванного прошлого скачивания). Такой слой
// не пойдёт через обёрнутый Fetcher, и без этой отметки прогресс навсегда
// застывал бы на 0 КБ со статусом «скачиваю», пока containerd распаковывает
// уже скачанные слои в снапшоты.
func (p *pullByteProgress) markExisting(dg digest.Digest) {
	p.mu.Lock()
	defer p.mu.Unlock()
	layer, ok := p.layers[dg]
	if !ok || layer.done {
		return
	}
	layer.done = true
	if layer.total > 0 {
		layer.downloaded = layer.total
	}
	layer.sentDownloaded = layer.downloaded
	p.updateAllDoneLocked()
}

func (p *pullByteProgress) updateAllDoneLocked() {
	if len(p.order) == 0 {
		return
	}
	for _, dg := range p.order {
		if !p.layers[dg].done {
			return
		}
	}
	p.allDone = true
}

// takeLines отдаёт новые строки прогресса в формате Docker API NDJSON:
// по строке на слой при изменении, «Pull complete» по завершении слоя и
// подпись о распаковке после загрузки всех слоёв.
func (p *pullByteProgress) takeLines() []map[string]any {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []map[string]any
	for _, dg := range p.order {
		layer := p.layers[dg]
		if layer.done {
			if !layer.sentDone {
				out = append(out, map[string]any{
					"status":         "Pull complete",
					"progressDetail": map[string]int64{"current": layer.total, "total": layer.total},
					"id":             layer.id,
				})
				layer.sentDone = true
				layer.sentDownloaded = layer.total
			}
			continue
		}
		if layer.downloaded != layer.sentDownloaded {
			out = append(out, map[string]any{
				"status":         "скачиваю слой",
				"progressDetail": map[string]int64{"current": layer.downloaded, "total": layer.total},
				"id":             layer.id,
			})
			layer.sentDownloaded = layer.downloaded
		}
	}
	if p.allDone && !p.reported {
		out = append(out, map[string]any{"status": "распаковываю слои в снапшоты"})
		p.reported = true
	}
	return out
}

func (p *pullByteProgress) heartbeatStatus(display string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.allDone {
		return "распаковываю слои " + display + " в снапшоты"
	}
	return "скачиваю " + display + " из реестра"
}

// progressResolver оборачивает Fetcher, чтобы считать байты слоёв при
// скачивании через containerd.Pull; Resolve/Pusher делегируются исходному.
type progressResolver struct {
	inner    remotes.Resolver
	progress *pullByteProgress
}

func (r *progressResolver) Resolve(ctx context.Context, ref string) (string, ocispec.Descriptor, error) {
	return r.inner.Resolve(ctx, ref)
}

func (r *progressResolver) Fetcher(ctx context.Context, ref string) (remotes.Fetcher, error) {
	fetcher, err := r.inner.Fetcher(ctx, ref)
	if err != nil {
		return nil, err
	}
	return &progressFetcher{inner: fetcher, progress: r.progress}, nil
}

func (r *progressResolver) Pusher(ctx context.Context, ref string) (remotes.Pusher, error) {
	return r.inner.Pusher(ctx, ref)
}

type progressFetcher struct {
	inner    remotes.Fetcher
	progress *pullByteProgress
}

func (f *progressFetcher) Fetch(ctx context.Context, desc ocispec.Descriptor) (io.ReadCloser, error) {
	rc, err := f.inner.Fetch(ctx, desc)
	if err != nil {
		return nil, err
	}
	return f.progress.wrapFetch(desc.Digest, rc), nil
}

// resolvePullLayers заранее получает список слоёв образа (разворачивая индекс
// платформ до манифеста linux/arm64), чтобы знать общий объём для прогресса.
// Ошибка здесь не должна ломать скачивание — тогда прогресс будет только
// строкой статуса.
func resolvePullLayers(ctx context.Context, resolver remotes.Resolver, ref string) ([]ocispec.Descriptor, error) {
	name, desc, err := resolver.Resolve(ctx, ref)
	if err != nil {
		return nil, err
	}
	fetcher, err := resolver.Fetcher(ctx, name)
	if err != nil {
		return nil, err
	}
	fetch := func(target ocispec.Descriptor) ([]byte, error) {
		rc, err := fetcher.Fetch(ctx, target)
		if err != nil {
			return nil, err
		}
		defer rc.Close()
		return io.ReadAll(io.LimitReader(rc, 16<<20))
	}
	for depth := 0; depth < 3; depth++ {
		data, err := fetch(desc)
		if err != nil {
			return nil, err
		}
		var manifest ocispec.Manifest
		if err := json.Unmarshal(data, &manifest); err == nil && len(manifest.Layers) > 0 {
			return manifest.Layers, nil
		}
		var index ocispec.Index
		if err := json.Unmarshal(data, &index); err == nil && len(index.Manifests) > 0 {
			var chosen *ocispec.Descriptor
			for i := range index.Manifests {
				candidate := index.Manifests[i]
				if candidate.Platform != nil &&
					candidate.Platform.OS == "linux" &&
					candidate.Platform.Architecture == "arm64" {
					chosen = &candidate
					break
				}
			}
			if chosen == nil {
				return nil, fmt.Errorf("в индексе нет манифеста linux/arm64")
			}
			desc = *chosen
			continue
		}
		return nil, fmt.Errorf("не удалось разобрать манифест образа")
	}
	return nil, fmt.Errorf("слишком много вложенных индексов образа")
}
