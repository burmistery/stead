package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	containerd "github.com/containerd/containerd/v2/client"
	specs "github.com/opencontainers/runtime-spec/specs-go"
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

// imageVolumeBaseName — историческое имя тома по образу: `neosmemo/memos:stable`
// → `memos`, `localhost:5000/ns/app@sha256:…` → `app`. Оставлено только для
// поиска томов, созданных прежними версиями агента, и их переименования в
// новый формат `image-XXXXXXXX`.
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

// cleanImageVolumeTarget нормализует путь монтирования так же, как это делает
// filepath.Clean для абсолютного пути контейнера.
func cleanImageVolumeTarget(target string) string {
	clean := filepath.Clean(strings.TrimSpace(target))
	if clean == "." {
		return "/"
	}
	return clean
}

// imageAutoBase — базовое имя образа для автотома (`neosmemo/memos:stable` →
// `memos`), обрезанное так, чтобы вместе с `-XXXXXXXX` имя не превышало 64
// символов.
func imageAutoBase(imageRef string) string {
	base := imageVolumeBaseName(imageRef)
	if len(base) > 55 {
		base = strings.TrimRight(base[:55], "-_.")
		if base == "" {
			base = "volume"
		}
	}
	return base
}

// imageVolumeName — имя автоматического тома для объявленного образом VOLUME:
// `<образ>-XXXXXXXX`, где `<образ>` — базовое имя образа (`memos`), а
// XXXXXXXX — первые 8 lowercase hex SHA-256 от канонического имени образа и
// пути монтирования. Одинаковый образ и путь всегда дают одно имя (данные
// переиспользуются при пересоздании), разные образы или пути — разные имена.
func imageVolumeName(imageRef, target string) string {
	canonical := normalizeImageRef(imageRef)
	if canonical == "" {
		canonical = strings.TrimSpace(imageRef)
	}
	key := canonical + "\x00" + cleanImageVolumeTarget(target)
	sum := sha256.Sum256([]byte(key))
	return imageAutoBase(imageRef) + "-" + fmt.Sprintf("%x", sum[:4])
}

// literalImageVolumeName — прежнее имя `image-XXXXXXXX` (буквальный префикс
// `image-` с тем же хешем): нужно только для поиска и переноса таких томов.
func literalImageVolumeName(imageRef, target string) string {
	canonical := normalizeImageRef(imageRef)
	if canonical == "" {
		canonical = strings.TrimSpace(imageRef)
	}
	key := canonical + "\x00" + cleanImageVolumeTarget(target)
	sum := sha256.Sum256([]byte(key))
	return "image-" + fmt.Sprintf("%x", sum[:4])
}

// imageVolumeNames — детерминированные имена томов для объявленных образом
// путей: каждый путь получает `image-XXXXXXXX` от образа и пути.
func imageVolumeNames(imageRef string, targets []string) []string {
	out := make([]string, len(targets))
	for i, target := range targets {
		out[i] = imageVolumeName(imageRef, target)
	}
	return out
}

// legacyImageVolumeNames — прежняя схема имён (образ или `<образ>-<8 hex
// пути>`): нужна только чтобы найти старые автоматические тома и перенести их
// данные в новый формат, не теряя пользовательские данные.
func legacyImageVolumeNames(imageRef string, targets []string) []string {
	base := imageVolumeBaseName(imageRef)
	out := make([]string, len(targets))
	for i, target := range targets {
		if i == 0 {
			out[i] = base
			continue
		}
		sum := sha256.Sum256([]byte(cleanImageVolumeTarget(target)))
		out[i] = base + "-" + fmt.Sprintf("%x", sum[:4])
	}
	return out
}

// legacyImageVolumeCandidates — имена, под которыми старый агент мог создать
// автоматический том для данного образа и пути.
func legacyImageVolumeCandidates(imageRef, target string) []string {
	base := imageVolumeBaseName(imageRef)
	sum := sha256.Sum256([]byte(cleanImageVolumeTarget(target)))
	candidates := []string{
		base + "-" + fmt.Sprintf("%x", sum[:4]),
		base,
		literalImageVolumeName(imageRef, target),
	}
	out := make([]string, 0, len(candidates))
	seen := map[string]bool{}
	for _, name := range candidates {
		if !seen[name] {
			seen[name] = true
			out = append(out, name)
		}
	}
	return out
}

// renameImageVolume переносит каталог тома и его метаданные на новое имя,
// сохраняя все файлы и метки (метка отображаемого имени не зависит от
// внутреннего имени).
func renameImageVolume(from, to string) error {
	if from == to {
		return nil
	}
	oldRoot := filepath.Join(volumesDir, from)
	newRoot := filepath.Join(volumesDir, to)
	if _, err := os.Lstat(newRoot); err == nil {
		return nil
	} else if !os.IsNotExist(err) {
		return err
	}
	if info, err := os.Lstat(oldRoot); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	} else if !info.IsDir() {
		return nil
	}
	if err := os.Rename(oldRoot, newRoot); err != nil {
		return fmt.Errorf("переименование тома %s → %s: %w", from, to, err)
	}
	oldMeta := filepath.Join(volumeMetaDir(), from+".json")
	if data, err := os.ReadFile(oldMeta); err == nil {
		var meta volumeMeta
		if json.Unmarshal(data, &meta) == nil || true {
			meta.Name = to
			if meta.Labels == nil {
				meta.Labels = map[string]string{}
			}
			_ = writeVolumeMeta(meta)
		}
		_ = os.Remove(oldMeta)
	} else if os.IsNotExist(err) {
		meta := volumeMeta{Name: to, CreatedAt: time.Now().UTC().Format(time.RFC3339Nano), Labels: map[string]string{}}
		if info, statErr := os.Stat(newRoot); statErr == nil {
			meta.CreatedAt = info.ModTime().UTC().Format(time.RFC3339Nano)
		}
		_ = writeVolumeMeta(meta)
	}
	return nil
}

// ensureImageVolumeMount подключает именованный том к пути контейнера:
// существующий том с тем же именем переиспользуется (данные приложения
// сохраняются при пересоздании контейнера), новый создаётся в
// `/var/lib/stead/volumes/<имя>` с метаданными.
func ensureImageVolumeMount(target, name string, legacyNames ...string) (MountSpec, error) {
	if !validVolumeName(name) {
		return MountSpec{}, fmt.Errorf("недопустимое имя тома %q", name)
	}
	if err := ensureVolumesRoot(); err != nil {
		return MountSpec{}, err
	}
	// Совместимость: если нового тома ещё нет, а старый автоматический том
	// существует, переносим его каталог и метаданные на новое имя, чтобы
	// приложение продолжило видеть свои данные.
	root := filepath.Join(volumesDir, name)
	if _, err := os.Lstat(root); os.IsNotExist(err) {
		for _, legacy := range legacyNames {
			if legacy == "" || legacy == name {
				continue
			}
			if _, lerr := os.Lstat(filepath.Join(volumesDir, legacy)); lerr == nil {
				if rerr := renameImageVolume(legacy, name); rerr != nil {
					return MountSpec{}, rerr
				}
				break
			}
		}
	}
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
// Имя автоматического тома — `image-XXXXXXXX` (детерминированно от образа и
// пути), поэтому один и тот же том виден во вкладке «Тома» и переживает
// пересоздание контейнера; старые имена (`filebrowser`, `filebrowser-…`)
// переносятся на новые с сохранением данных.
func addImageVolumeMounts(imageRef string, declared []string, mounts []MountSpec) ([]MountSpec, error) {
	targets, err := missingImageVolumeTargets(declared, mounts)
	if err != nil {
		return nil, err
	}
	if len(targets) == 0 {
		return mounts, nil
	}
	names := imageVolumeNames(imageRef, targets)
	legacyNames := legacyImageVolumeNames(imageRef, targets)
	out := append([]MountSpec{}, mounts...)
	for i, target := range targets {
		candidates := append([]string{}, legacyNames[i])
		for _, candidate := range legacyImageVolumeCandidates(imageRef, target) {
			found := false
			for _, existing := range candidates {
				if existing == candidate {
					found = true
					break
				}
			}
			if !found {
				candidates = append(candidates, candidate)
			}
		}
		mount, err := ensureImageVolumeMount(target, names[i], candidates...)
		if err != nil {
			return nil, err
		}
		out = append(out, mount)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Target < out[j].Target })
	return out, nil
}

// refreshMountSources переписывает в OCI spec контейнера источники
// bind-монтирований томов на актуальные пути из mount-записей. Нужно после
// переименования тома: containerd хранит spec с абсолютным путём источника
// (`/var/lib/stead/volumes/<имя>`), и без обновления spec запуск задачи падает
// на runc `open /var/lib/stead/volumes/<старое имя>: no such file or
// directory`.
func refreshMountSources(spec *specs.Spec, mounts []MountSpec) bool {
	if spec == nil {
		return false
	}
	desired := make(map[string]string, len(mounts))
	for _, m := range mounts {
		target := strings.TrimSpace(m.Target)
		if target == "" {
			continue
		}
		switch m.Type {
		case "volume":
			if m.Name == "" {
				continue
			}
			desired[filepath.Clean(target)] = filepath.Join(volumesDir, m.Name)
		case "bind":
			if m.Source == "" {
				continue
			}
			desired[filepath.Clean(target)] = m.Source
		}
	}
	changed := false
	for i := range spec.Mounts {
		m := &spec.Mounts[i]
		if m.Type != "bind" {
			continue
		}
		src, ok := desired[filepath.Clean(m.Destination)]
		if ok && src != m.Source {
			m.Source = src
			changed = true
		}
	}
	return changed
}

// syncContainerSpecMounts обновляет сохранённый в containerd OCI spec
// контейнера под текущие монтирования (после переноса имени тома).
func (a *Agent) syncContainerSpecMounts(mc *managedContainer) error {
	if a == nil || a.client == nil || mc == nil {
		return nil
	}
	a.mu.Lock()
	mounts := append([]MountSpec{}, mc.Mounts...)
	a.mu.Unlock()
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return err
	}
	spec, err := container.Spec(a.ctx)
	if err != nil {
		return err
	}
	if !refreshMountSources(spec, mounts) {
		return nil
	}
	return container.Update(a.ctx, containerd.UpdateContainerOpts(containerd.WithSpec(spec)))
}

// updateContainerConfigLabels сохраняет изменённую конфигурацию контейнера
// (например, переименованные автоматические тома) в метках containerd.
func (a *Agent) updateContainerConfigLabels(mc *managedContainer) error {
	if a.client == nil || mc == nil {
		return nil
	}
	container, err := a.client.LoadContainer(a.ctx, mc.ID)
	if err != nil {
		return err
	}
	cfg := mc.toConfig()
	labels := containerConfigLabels(cfg, true)
	labels["stead.netmode"] = mc.NetMode
	_, err = container.SetLabels(a.ctx, labels)
	return err
}

// migrateLegacyImageVolumes переносит старые автоматические тома
// (`filebrowser`, `filebrowser-<8hex>`) в формат `image-XXXXXXXX` при старте
// гостя: контейнеры ещё остановлены, поэтому каталоги томов можно безопасно
// переименовать, а метки containerd — обновить. Так уже существующие данные
// владельца остаются на месте и видны в списке томов под новым именем.
func (a *Agent) migrateLegacyImageVolumes() {
	if a == nil || a.client == nil {
		return
	}
	a.mu.Lock()
	containers := make([]*managedContainer, 0, len(a.containers))
	for _, mc := range a.containers {
		containers = append(containers, mc)
	}
	a.mu.Unlock()
	for _, mc := range containers {
		if mc == nil || mc.ImageRef == "" || len(mc.Mounts) == 0 {
			continue
		}
		declared := map[string]bool(nil)
		if imageName, _, err := a.findImageInfo(mc.ImageRef); err == nil {
			if info, gerr := a.client.ImageService().Get(a.ctx, imageName); gerr == nil {
				image := containerd.NewImage(a.client, info)
				if defaults, derr := a.imageDefaults(image); derr == nil {
					declared = make(map[string]bool, len(defaults.Volumes))
					for _, path := range defaults.Volumes {
						declared[cleanImageVolumeTarget(path)] = true
					}
				}
			}
		}
		a.mu.Lock()
		mounts := append([]MountSpec{}, mc.Mounts...)
		a.mu.Unlock()
		changed := false
		for i, m := range mounts {
			if m.Type != "volume" || m.Name == "" {
				continue
			}
			target := cleanImageVolumeTarget(m.Target)
			if declared != nil && !declared[target] {
				continue
			}
			newName := imageVolumeName(mc.ImageRef, target)
			if m.Name == newName {
				continue
			}
			legacy := false
			for _, candidate := range legacyImageVolumeCandidates(mc.ImageRef, target) {
				if m.Name == candidate {
					legacy = true
					break
				}
			}
			if !legacy {
				continue
			}
			if err := renameImageVolume(m.Name, newName); err != nil {
				log.Printf("том %s: перенос в %s: %v", m.Name, newName, err)
				continue
			}
			mounts[i].Name = newName
			changed = true
			log.Printf("том %s перенесён в новый формат: %s → %s", target, m.Name, newName)
		}
		if !changed {
			continue
		}
		a.mu.Lock()
		mc.Mounts = mounts
		a.mu.Unlock()
		if err := a.updateContainerConfigLabels(mc); err != nil {
			log.Printf("контейнер %s: сохранение новых имён томов: %v", mc.Name, err)
		}
		if err := a.syncContainerSpecMounts(mc); err != nil {
			log.Printf("контейнер %s: обновление монтирований в spec: %v", mc.Name, err)
		}
	}
}
