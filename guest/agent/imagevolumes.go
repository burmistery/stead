package main

import (
	"crypto/sha256"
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

// imageVolumeBaseName — имя тома по образу: `neosmemo/memos:stable` → `memos`,
// `localhost:5000/ns/app@sha256:…` → `app`. Недопустимые для имени тома
// символы заменяются на `-`; пустой результат — `volume`.
func imageVolumeBaseName(imageRef string) string {
	ref := strings.TrimSpace(imageRef)
	if idx := strings.Index(ref, "@"); idx >= 0 {
		ref = ref[:idx]
	}
	if slash := strings.LastIndex(ref, "/"); slash >= 0 {
		ref = ref[slash+1:]
	}
	if colon := strings.Index(ref, ":"); colon >= 0 {
		ref = ref[:colon]
	}
	var b strings.Builder
	for _, r := range strings.ToLower(ref) {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9', r == '-', r == '_', r == '.':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
	}
	name := strings.Trim(b.String(), "-_.")
	if name == "" {
		name = "volume"
	}
	if len(name) > 64 {
		sum := sha256.Sum256([]byte(name))
		name = name[:55] + "-" + fmt.Sprintf("%x", sum[:4])
	}
	return name
}

// imageVolumeNames — детерминированные имена томов для объявленных образом
// путей: первый путь получает имя образа (`memos`), дополнительные —
// `<имя>-<8 hex пути>`, чтобы данные разных путей одного образа не смешались.
func imageVolumeNames(imageRef string, targets []string) []string {
	base := imageVolumeBaseName(imageRef)
	out := make([]string, len(targets))
	for i, target := range targets {
		if i == 0 {
			out[i] = base
			continue
		}
		sum := sha256.Sum256([]byte(target))
		out[i] = base + "-" + fmt.Sprintf("%x", sum[:4])
	}
	return out
}

// ensureImageVolumeMount подключает именованный том к пути контейнера:
// существующий том с тем же именем переиспользуется (данные приложения
// сохраняются при пересоздании контейнера), новый создаётся в
// `/var/lib/stead/volumes/<имя>` с метаданными.
func ensureImageVolumeMount(target, name string) (MountSpec, error) {
	if !validVolumeName(name) {
		return MountSpec{}, fmt.Errorf("недопустимое имя тома %q", name)
	}
	if err := ensureVolumesRoot(); err != nil {
		return MountSpec{}, err
	}
	root := filepath.Join(volumesDir, name)
	if info, err := os.Lstat(root); err == nil {
		if !info.IsDir() {
			return MountSpec{}, fmt.Errorf("том %s повреждён: не каталог", name)
		}
		if _, err := os.Stat(filepath.Join(volumeMetaDir(), name+".json")); os.IsNotExist(err) {
			meta := volumeMeta{
				Name:      name,
				CreatedAt: time.Now().UTC().Format(time.RFC3339Nano),
				Labels:    map[string]string{},
			}
			if err := writeVolumeMeta(meta); err != nil {
				return MountSpec{}, err
			}
		} else if err != nil {
			return MountSpec{}, err
		}
	} else if os.IsNotExist(err) {
		if err := os.MkdirAll(root, 0o755); err != nil {
			return MountSpec{}, fmt.Errorf("каталог тома %s: %w", name, err)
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
	} else {
		return MountSpec{}, err
	}
	return MountSpec{Type: "volume", Name: name, Target: target}, nil
}

// addImageVolumeMounts добавляет к монтированиям контейнера именованные тома
// для объявленных образом VOLUME, которых ещё нет среди явных монтирований.
// Имя берётся по образу (`neosmemo/memos` → том `memos`), поэтому один и тот
// же том виден во вкладке «Тома» и переживает пересоздание контейнера.
func addImageVolumeMounts(imageRef string, declared []string, mounts []MountSpec) ([]MountSpec, error) {
	targets, err := missingImageVolumeTargets(declared, mounts)
	if err != nil {
		return nil, err
	}
	if len(targets) == 0 {
		return mounts, nil
	}
	names := imageVolumeNames(imageRef, targets)
	out := append([]MountSpec{}, mounts...)
	for i, target := range targets {
		mount, err := ensureImageVolumeMount(target, names[i])
		if err != nil {
			return nil, err
		}
		out = append(out, mount)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Target < out[j].Target })
	return out, nil
}
