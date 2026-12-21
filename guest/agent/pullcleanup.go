package main

import (
	"context"
	"log"
	"time"

	"github.com/containerd/containerd/v2/core/content"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

// cleanupIncompleteIngests убирает недокачанные ingest'ы слоёв этого образа.
//
// После обрыва загрузки (отмена, уход приложения в фон, потеря сети) в
// content store остаётся незавершённый ingest слоя. containerd при следующем
// Pull открывает тот же ref и пытается дозаписать слой с прежнего смещения
// через HTTP Range к ссылке реестра; у подписанной ссылки GitHub/ghcr она
// протухает или обрывается, и загрузка падает с «unable to resume write to
// layer-…». Чистим такие ingest'ы перед новым Pull — слой скачивается заново.
//
// Вызывается только при удерживаемом pullMu, когда других активных
// скачиваний нет; трогаем лишь ref'ы слоёв текущего образа.
func cleanupIncompleteIngests(ctx context.Context, store content.Store, canonical string, layers []ocispec.Descriptor) {
	if len(layers) == 0 {
		return
	}
	refs := make(map[string]bool, len(layers))
	for _, layer := range layers {
		if layer.Digest != "" {
			refs["layer-"+layer.Digest.String()] = true
		}
	}
	cleanupCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	ctx = cleanupCtx
	statuses, err := store.ListStatuses(ctx)
	if err != nil {
		log.Printf("образ %s: не удалось прочитать незавершённые загрузки: %v", canonical, err)
		return
	}
	for _, status := range statuses {
		if !refs[status.Ref] {
			continue
		}
		if err := store.Abort(ctx, status.Ref); err != nil {
			log.Printf("образ %s: не удалось убрать незавершённую загрузку %s: %v", canonical, status.Ref, err)
			continue
		}
		if status.Offset > 0 {
			log.Printf("образ %s: убрана незавершённая загрузка %s (%d байт)", canonical, status.Ref, status.Offset)
		}
	}
}
