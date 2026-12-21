package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/containerd/containerd/v2/core/remotes"
	"github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

// pullByteProgress считает прочитанные из реестра байты слоёв по мере того,
// как containerd тянет их через обёрнутый Fetcher. Готового колбэка прогресса
// в containerd v2.0.10 нет, поэтому считаем на чтении тела слоя.
type pullByteProgress struct {
	mu          sync.Mutex
	layers      map[digest.Digest]*pullLayerProgress
	order       []digest.Digest
	total       int64
	allDone     bool
	reported    bool
	startedAt   bool
	chainIDs    []string
	unpacked    int
	unpackSince time.Time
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

func (p *pullByteProgress) setChainIDs(chainIDs []string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.chainIDs) > 0 {
		return
	}
	p.chainIDs = append([]string(nil), chainIDs...)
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
		p.unpackSince = time.Now()
		status := "распаковываю слои"
		if total := len(p.chainIDs); total > 0 {
			status = fmt.Sprintf("распаковываю слои: 0 из %d, прошло 0:00", total)
		}
		out = append(out, map[string]any{"status": status})
		p.reported = true
	}
	return out
}

func (p *pullByteProgress) isAllDone() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.allDone
}

func (p *pullByteProgress) setUnpacked(count int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if count < 0 {
		count = 0
	}
	if total := len(p.chainIDs); total > 0 && count > total {
		count = total
	}
	p.unpacked = count
}

func (p *pullByteProgress) unpackedCount() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.unpacked
}

func (p *pullByteProgress) chainIDList() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]string(nil), p.chainIDs...)
}

func formatPullDuration(d time.Duration) string {
	if d < 0 {
		d = 0
	}
	seconds := int(d.Round(time.Second).Seconds())
	return fmt.Sprintf("%d:%02d", seconds/60, seconds%60)
}

func (p *pullByteProgress) unpackStatusLocked(now time.Time) string {
	elapsed := time.Duration(0)
	if !p.unpackSince.IsZero() {
		elapsed = now.Sub(p.unpackSince)
	}
	total := len(p.chainIDs)
	done := p.unpacked
	if total > 0 {
		text := fmt.Sprintf("распаковываю слои: %d из %d, прошло %s", done, total, formatPullDuration(elapsed))
		if done > 0 && done < total {
			eta := time.Duration(float64(elapsed) * float64(total-done) / float64(done))
			text += ", ~осталось " + formatPullDuration(eta)
		}
		return text
	}
	if elapsed >= time.Second {
		return "распаковываю слои, прошло " + formatPullDuration(elapsed)
	}
	return "распаковываю слои"
}

func (p *pullByteProgress) unpackStatus(now time.Time) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.unpackStatusLocked(now)
}

func (p *pullByteProgress) heartbeatStatus(display string) string {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.allDone {
		return p.unpackStatusLocked(time.Now())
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

// pullImageLayout — слои образа и chainID снапшотов в порядке применения.
// По chainID гость считает, сколько слоёв уже распаковано в снапшоты.
type pullImageLayout struct {
	Layers   []ocispec.Descriptor
	ChainIDs []string
}

// resolvePullLayers заранее получает список слоёв образа (разворачивая индекс
// платформ до манифеста linux/arm64), чтобы знать общий объём для прогресса,
// и chainID слоёв из конфига образа. Ошибка здесь не должна ломать скачивание —
// тогда прогресс будет только строкой статуса.
func resolvePullLayers(ctx context.Context, resolver remotes.Resolver, ref string) (pullImageLayout, error) {
	name, desc, err := resolver.Resolve(ctx, ref)
	if err != nil {
		return pullImageLayout{}, err
	}
	fetcher, err := resolver.Fetcher(ctx, name)
	if err != nil {
		return pullImageLayout{}, err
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
			return pullImageLayout{}, err
		}
		var manifest ocispec.Manifest
		if err := json.Unmarshal(data, &manifest); err == nil && len(manifest.Layers) > 0 {
			layout := pullImageLayout{Layers: manifest.Layers}
			if manifest.Config.Digest != "" {
				if configData, cfgErr := fetch(manifest.Config); cfgErr == nil {
					var config struct {
						RootFS struct {
							DiffIDs []digest.Digest `json:"diff_ids"`
						} `json:"rootfs"`
					}
					if json.Unmarshal(configData, &config) == nil && len(config.RootFS.DiffIDs) > 0 {
						layout.ChainIDs = layerChainIDs(config.RootFS.DiffIDs)
					}
				}
			}
			return layout, nil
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
				return pullImageLayout{}, fmt.Errorf("в индексе нет манифеста linux/arm64")
			}
			desc = *chosen
			continue
		}
		return pullImageLayout{}, fmt.Errorf("не удалось разобрать манифест образа")
	}
	return pullImageLayout{}, fmt.Errorf("слишком много вложенных индексов образа")
}

// layerChainIDs считает chainID так же, как containerd при распаковке:
// первый слой — свой diff_id, каждый следующий — sha256(предыдущий chainID + " " + diff_id).
func layerChainIDs(diffIDs []digest.Digest) []string {
	if len(diffIDs) == 0 {
		return nil
	}
	out := make([]string, len(diffIDs))
	out[0] = diffIDs[0].String()
	for i := 1; i < len(diffIDs); i++ {
		parent := digest.FromBytes([]byte(out[i-1] + " " + diffIDs[i].String()))
		out[i] = parent.String()
	}
	return out
}
