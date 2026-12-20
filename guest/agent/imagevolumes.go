package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// missingImageVolumeTargets возвращает пути из image.Config.Volumes (VOLUME в
// Dockerfile), которые не перекрыты явными томами/bind-монтированиями
// контейнера. Пути нормализуются; служебные точки (/etc/hosts и т.п.)
// запрещены, как и в parseMounts.
func missingImageVolumeTargets(declared []string, mounts []MountSpec) ([]string, error) {
	occupied := make(map[string]bool, len(mounts))
	for _, m := range mounts {
		target := strings.TrimSpace(m.Target)
		if target == "" {
			continue
		}
		if !validContainerTarget(target) {
			continue
		}
		occupied[filepath.Clean(target)] = true
	}
	seen := map[string]bool{}
	var out []string
	for _, raw := range declared {
		target := strings.TrimSpace(raw)
		if target == "" {
			continue
		}
		if !validContainerTarget(target) {
			return nil, fmt.Errorf("образ объявляет недопустимый том %q", raw)
		}
		clean := filepath.Clean(target)
		if occupied[clean] || seen[clean] {
			continue
		}
		seen[clean] = true
		out = append(out, clean)
	}
	sort.Strings(out)
	return out, nil
}

func sortedImageVolumes(volumes map[string]struct{}) []string {
	out := make([]string, 0, len(volumes))
	for path := range volumes {
		if strings.TrimSpace(path) != "" {
			out = append(out, path)
		}
	}
	sort.Strings(out)
	return out
}

// newAnonymousVolumeName создаёт имя анонимного тома в стиле Docker: 64
// шестнадцатеричных символа. Случайность криптографическая (randomHex).
func newAnonymousVolumeName() (string, error) {
	if err := ensureVolumesRoot(); err != nil {
		return "", err
	}
	for attempt := 0; attempt < 8; attempt++ {
		name := randomHex(32)
		if !validVolumeName(name) {
			continue
		}
		_, err := os.Lstat(filepath.Join(volumesDir, name))
		if os.IsNotExist(err) {
			return name, nil
		}
		if err != nil {
			return "", err
		}
	}
	return "", fmt.Errorf("не удалось подобрать свободное имя анонимного тома")
}

func createAnonymousVolumeMount(target string) (MountSpec, error) {
	name, err := newAnonymousVolumeName()
	if err != nil {
		return MountSpec{}, err
	}
	root := filepath.Join(volumesDir, name)
	if err := os.MkdirAll(root, 0o755); err != nil {
		return MountSpec{}, fmt.Errorf("каталог анонимного тома %s: %w", root, err)
	}
	meta := volumeMeta{
		Name:      name,
		CreatedAt: time.Now().UTC().Format(time.RFC3339Nano),
		Labels:    map[string]string{},
	}
	if err := writeVolumeMeta(meta); err != nil {
		_ = os.RemoveAll(root)
		return MountSpec{}, err
	}
	return MountSpec{Type: "volume", Name: name, Target: target}, nil
}

// addImageVolumeMounts добавляет к монтированиям контейнера анонимные тома
// для объявленных образом VOLUME, которых ещё нет среди явных монтирований:
// так Docker создаёт том `/var/opt/memos` у neosmemo/memos, и он появляется
// в списке томов и переживает перезапуск/пересоздание контейнера.
func addImageVolumeMounts(declared []string, mounts []MountSpec) ([]MountSpec, error) {
	targets, err := missingImageVolumeTargets(declared, mounts)
	if err != nil {
		return nil, err
	}
	if len(targets) == 0 {
		return mounts, nil
	}
	out := append([]MountSpec{}, mounts...)
	for _, target := range targets {
		mount, err := createAnonymousVolumeMount(target)
		if err != nil {
			return nil, err
		}
		out = append(out, mount)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Target < out[j].Target })
	return out, nil
}
